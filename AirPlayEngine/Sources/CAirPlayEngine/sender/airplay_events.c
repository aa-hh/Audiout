/*
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
 */

#ifdef HAVE_CONFIG_H
# include <config.h>
#endif

#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <inttypes.h>
#include <errno.h>
#include <sys/socket.h>

#include <pthread.h>
#include <event2/event.h>
#include <event2/buffer.h>
#include <plist/plist.h>

#include "airplay_events.h"
#include "commands.h"
#include "misc.h"
#include "logger.h"
#include "player.h"
#include "pair_ap/pair.h"
#include "engine_bridge.h" /* airplayengine_remote_fire — inbound device volume */

#define RTSP_VERSION "RTSP/1.0"

enum airplay_events
{
  AIRPLAY_EVENT_UNKNOWN,
  AIRPLAY_EVENT_PLAY,
  AIRPLAY_EVENT_PAUSE,
  AIRPLAY_EVENT_NEXT,
  AIRPLAY_EVENT_PREV,
  // [AirPlayEngine vendored change 2026-11-17] plps (the toggle) and dvlc (the
  // speaker's own new volume), from upstream 8ed84f2b.
  AIRPLAY_EVENT_TOGGLE,
  AIRPLAY_EVENT_VOLUME,
};

struct airplay_events_client
{
  char *name;
  uint64_t device_id; /* engine-added: which output_device this channel belongs
                       * to, so an inbound volume change routes to that speaker. */
  int fd;
  struct event *listener;
  struct pair_cipher_context *cipher_ctx;

  struct evbuffer *incoming;
  struct evbuffer *pending;

  struct airplay_events_client *next;
};

struct rtsp_message
{
  int content_length;
  char *content_type;
  char *first_line;
  int cseq;

  const uint8_t *body;
  size_t bodylen;

  const uint8_t *data;
  size_t datalen;
};


static pthread_t thread_id;
static struct event_base *evbase;
static struct commands_base *cmdbase;
static struct airplay_events_client *airplay_events_clients;

// Forwards
static void
incoming_cb(int fd, short what, void *arg);


/* ---------------------------- Client handling ----------------------------- */

static void
client_free(struct airplay_events_client *client)
{
  if (!client)
    return;

  if (client->listener)
    event_free(client->listener);

  evbuffer_free(client->incoming);
  evbuffer_free(client->pending);

  free(client->name);
  pair_cipher_free(client->cipher_ctx);

  if (client->fd >= 0)
    close(client->fd);

  free(client);
}

static void
client_remove(struct airplay_events_client *client)
{
  struct airplay_events_client *iter;

  if (client == airplay_events_clients)
    airplay_events_clients = client->next;
  else
    {
      for (iter = airplay_events_clients; iter && (iter->next != client); iter = iter->next)
	; /* EMPTY */

      if (iter)
	iter->next = client->next;
    }

  client_free(client);
}

static int
client_add(const char *name, uint64_t device_id, int fd, const uint8_t *key, size_t key_len)
{
  struct airplay_events_client *client;

  CHECK_NULL(L_AIRPLAY, client = calloc(1, sizeof(struct airplay_events_client)));
  CHECK_NULL(L_AIRPLAY, client->name = strdup(name));
  CHECK_NULL(L_AIRPLAY, client->incoming = evbuffer_new());
  CHECK_NULL(L_AIRPLAY, client->pending = evbuffer_new());

  client->device_id = device_id;
  client->fd = fd;

  client->listener = event_new(evbase, fd, EV_READ | EV_PERSIST, incoming_cb, client);
  if (!client->listener)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Could not listen for AirPlay events from '%s', invalid fd or out of memory\n", name);
      goto error;
    }

  client->cipher_ctx = pair_cipher_new(PAIR_CLIENT_HOMEKIT_NORMAL, PAIR_CHANNEL_EVENTS, key, key_len, NULL);
  if (!client->cipher_ctx)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Could not listen for AirPlay events from '%s': Could not create ciphering context\n", name);
      goto error;
    }

  event_add(client->listener, NULL);

  client->next = airplay_events_clients;
  airplay_events_clients = client;

  return 0;

 error:
  client_free(client);
  return -1;
}


/* -------------------------------- Ciphering ------------------------------- */

static int
buffer_decrypt(struct evbuffer *output, struct evbuffer *input, struct pair_cipher_context *cipher_ctx)
{
  uint8_t *in;
  size_t in_len;
  ssize_t bytes_decrypted;
  uint8_t *plain;
  size_t plain_len;

  in = evbuffer_pullup(input, -1);
  in_len = evbuffer_get_length(input);

  // Note that bytes_decrypted is not necessarily equal to plain_len
  bytes_decrypted = pair_decrypt(&plain, &plain_len, in, in_len, cipher_ctx);
  if (bytes_decrypted < 0)
    return -1;

  evbuffer_add(output, plain, plain_len);
  evbuffer_drain(input, bytes_decrypted);
  free(plain);
  return 0;
}

static int
buffer_encrypt(struct evbuffer *output, uint8_t *in, size_t in_len, struct pair_cipher_context *cipher_ctx)
{
  uint8_t *out;
  size_t out_len;
  int ret;

  ret = pair_encrypt(&out, &out_len, in, in_len, cipher_ctx);
  if (ret < 0)
    return -1;

  evbuffer_add(output, out, out_len);
  free(out);
  return 0;
}


/* --------------------- Message construction/parsing ----------------------- */

static void
response_headers_add(struct evbuffer *response, int cseq, size_t content_length, const char *content_type)
{
  evbuffer_add_printf(response, "%s 200 OK\r\n", RTSP_VERSION);
  evbuffer_add_printf(response, "Server: %s/1.0\r\n", PACKAGE_NAME);
  if (content_length)
    evbuffer_add_printf(response, "Content-Length: %zu\r\n", content_length);
  if (content_type)
    evbuffer_add_printf(response, "Content-Type: %s\r\n", content_type);
  if (cseq)
    evbuffer_add_printf(response, "CSeq: %d\r\n", cseq);
  evbuffer_add_printf(response, "\r\n");
}

static void
response_create_from_raw(struct evbuffer *response, uint8_t *body, size_t body_len, int cseq, const char *content_type)
{
  response_headers_add(response, cseq, body_len, content_type);

  if (body)
    evbuffer_add(response, body, body_len);
}

static int
body_find(uint8_t **body, size_t *body_len, uint8_t *in, size_t in_len)
{
  const char *plist_header = "bplist";
  size_t plist_header_len = strlen(plist_header);

  *body_len = in_len;
  for (*body = in; *body_len > plist_header_len; (*body)++, (*body_len)--)
    {
      if (memcmp(*body, plist_header, plist_header_len) == 0)
	return 0;
    }

  return -1;
}

// [AirPlayEngine vendored change 2026-11-17] Ported from upstream f90d4bae
// (rtsp_incomplete), plus *msg_len so incoming_cb can answer each message in a
// buffer that holds more than one. A HomePod sends a ~965 byte Siri command as
// 920 + 45 bytes; parsing each read on its own dropped both halves.
//
// Returns 1 if the RTSP message is not fully received yet (headers or body
// still incomplete), 0 if it is complete (*msg_len = its length; headers only
// when there is no Content-Length), -1 if the buffer or the announced body is
// implausibly large and should be discarded
#define RTSP_EVENT_MAX_LEN 65536
static int
rtsp_incomplete(const uint8_t *in, size_t in_len, size_t *msg_len)
{
  const char *hdr_end;
  const char *cl;
  size_t hdr_len;
  size_t content_length;

  if (in_len > RTSP_EVENT_MAX_LEN)
    return -1;

  hdr_end = memmem(in, in_len, "\r\n\r\n", 4);
  if (!hdr_end)
    return 1;

  hdr_len = hdr_end + 4 - (const char *)in;

  cl = memmem(in, hdr_len, "Content-Length:", 15);
  if (!cl)
    {
      *msg_len = hdr_len;
      return 0;
    }

  // The header region always ends with "\r\n\r\n", so strtoul will stop
  // before the end of the buffer
  content_length = strtoul(cl + 15, NULL, 10);
  if (content_length > RTSP_EVENT_MAX_LEN) // Also keeps the sum below from wrapping
    return -1;

  if (in_len < hdr_len + content_length)
    return 1;

  *msg_len = hdr_len + content_length;
  return 0;
}

// [AirPlayEngine vendored change 2026-11-17] From upstream 8ed84f2b.
// The volume of a dvlc event (0 to 1), at the top level or in params
static int
event_volume_get(double *volume, plist_t request)
{
  plist_t item;
  plist_t params;
  uint64_t uval;

  item = plist_dict_get_item(request, "volume");
  if (!item)
    {
      params = plist_dict_get_item(request, "params");
      if (params && plist_get_node_type(params) == PLIST_DICT)
	item = plist_dict_get_item(params, "volume");
    }

  if (!item)
    return -1;

  if (plist_get_node_type(item) == PLIST_REAL)
    plist_get_real_val(item, volume);
  else if (plist_get_node_type(item) == PLIST_UINT) // e.g. 0 or 1
    {
      plist_get_uint_val(item, &uval);
      *volume = uval;
    }
  else
    return -1;

  if (*volume < 0.0 || *volume > 1.0)
    return -1;

  return 0;
}

// [AirPlayEngine vendored change 2026-11-17] *volume out for dvlc (upstream 8ed84f2b)
static int
rtsp_parse(enum airplay_events *event, double *volume, uint8_t *in, size_t in_len)
{
  uint8_t *body;
  size_t body_len;
  plist_t request = NULL;
  plist_t item;
  char *type = NULL;
  char *value = NULL;
  int ret;

  DHEXDUMP(E_DBG, L_AIRPLAY, in, in_len, "Incoming event\n");

  ret = body_find(&body, &body_len, in, in_len);
  if (ret < 0)
    {
      DPRINTF(E_WARN, L_AIRPLAY, "Could not parse incoming event, no plist body found\n");
      return -1;
    }

  plist_from_bin((char *)body, (uint32_t)body_len, &request);
  if (!request)
    {
      DPRINTF(E_WARN, L_AIRPLAY, "Could not parse incoming event plist\n");
      return -1;
    }

  item = plist_dict_get_item(request, "type");
  if (item)
    {
      plist_get_string_val(item, &type);
    }

  item = plist_dict_get_item(request, "value");
  if (item)
    {
      plist_get_string_val(item, &value);
    }

  if (!type || !value)
    {
      DPRINTF(E_DBG, L_AIRPLAY, "AirPlay event has no type/value: type=%s, value=%s\n", type, value);
      goto error;
    }
  else if (strcmp(type, "sendMediaRemoteCommand") != 0)
    {
      DPRINTF(E_DBG, L_AIRPLAY, "Incoming event not of type sendMediaRemoteCommand\n");
      goto error;
    }

  DPRINTF(E_INFO, L_AIRPLAY, "Received event type '%s', value '%s'\n", type, value);

  if (strcmp(value, "paus") == 0)
    *event = AIRPLAY_EVENT_PAUSE;
  else if (strcmp(value, "play") == 0)
    *event = AIRPLAY_EVENT_PLAY;
  else if (strcmp(value, "nitm") == 0)
    *event = AIRPLAY_EVENT_NEXT;
  else if (strcmp(value, "pitm") == 0)
    *event = AIRPLAY_EVENT_PREV;
  // [AirPlayEngine vendored change 2026-11-17] From upstream 8ed84f2b: plps was
  // ignored, and dvlc fell to UNKNOWN, so a volume change made with Siri or the
  // speaker's buttons was dropped without a log line.
  else if (strcmp(value, "plps") == 0)
    *event = AIRPLAY_EVENT_TOGGLE;
  else if (strcmp(value, "dvlc") == 0 && event_volume_get(volume, request) == 0)
    *event = AIRPLAY_EVENT_VOLUME; // The device changed its volume (Siri, buttons)
  else
    *event = AIRPLAY_EVENT_UNKNOWN;

  free(type);
  free(value);
  plist_free(request);
  return 0;

 error:
  free(type);
  free(value);
  plist_free(request);
  return -1;
}


/* Some receivers report a change to their OWN volume back to the sender on this
 * event channel as an RTSP SET_PARAMETER carrying a `volume: <dB>` line — the
 * same text/parameters shape the sender sends outbound (airplay.c
 * payload_make_set_volume). OwnTone fed the inbound value through
 * device_volume_to_pct; an audio-only sender never parsed it, so a knob turn on
 * the speaker was silently dropped here.
 *
 * Scan for a `volume:` header line and map its dB to a normalized 0..1 level.
 * The dB<->level map mirrors the outbound path for the default max_volume
 * (airplay_volume_from_pct: -30..0 dB <-> 0..1), and <= -30 dB (including the
 * -144 mute sentinel) clamps to 0. Returns 0 and sets *out on a match, -1 if no
 * valid volume line is present (the caller then tries the transport path). */
static int
volume_parse(const uint8_t *in, size_t in_len, double *out)
{
  static const char key[] = "volume:";
  const size_t keylen = sizeof(key) - 1;
  const uint8_t *p;
  const uint8_t *end = in + in_len;

  for (p = in; p + keylen <= end; p++)
    {
      // Only match at the very start or at the start of a header line, so we
      // don't false-match "volume:" bytes buried inside a binary plist body.
      if (p != in && p[-1] != '\n')
	continue;
      if (memcmp(p, key, keylen) != 0)
	continue;

      p += keylen;
      while (p < end && (*p == ' ' || *p == '\t'))
	p++;

      // strtod needs a NUL-terminated token; copy up to the line end.
      char buf[32];
      size_t n = 0;
      while (p < end && n < sizeof(buf) - 1 && *p != '\r' && *p != '\n')
	buf[n++] = (char)*p++;
      buf[n] = '\0';

      char *endp = NULL;
      double db = strtod(buf, &endp);
      if (endp == buf) // not a number after "volume:" — keep scanning
	continue;

      if (db <= -30.0)
	*out = 0.0;
      else if (db >= 0.0)
	*out = 1.0;
      else
	*out = (db + 30.0) / 30.0;
      return 0;
    }

  return -1;
}

/* Interpret a raw receiver-reported volume figure as a normalized 0..1 level.
 * AirPlay/RAOP volume is dB (-30..0, -144 = mute), but a receiver might report a
 * 0..1 fraction or a 0..100 percent — disambiguate by range. (0.0 is read as a
 * fraction/mute; a true 0 dB "max" is the one ambiguous case, rare for a knob.) */
static double
volume_normalize(double v)
{
  if (v < 0.0)    return v <= -30.0 ? 0.0 : (v + 30.0) / 30.0; /* dB */
  if (v <= 1.0)   return v;                                    /* fraction */
  if (v <= 100.0) return v / 100.0;                            /* percent */
  return 1.0;
}

/* Case-insensitive "does this dict key contain 'volume'". Portable (no
 * strcasestr) and bounds-safe. */
static int
key_is_volume(const char *key)
{
  static const char needle[] = "volume";
  size_t klen, nlen = sizeof(needle) - 1;
  size_t i, j;

  if (!key)
    return 0;
  klen = strlen(key);
  for (i = 0; i + nlen <= klen; i++)
    {
      for (j = 0; j < nlen; j++)
	{
	  char c = key[i + j];
	  if (c >= 'A' && c <= 'Z')
	    c += 32;
	  if (c != needle[j])
	    break;
	}
      if (j == nlen)
	return 1;
    }
  return 0;
}

/* Read a numeric value out of a plist node (real, unsigned int, or a numeric
 * string). Returns 0 and sets *out on success. */
static int
plist_number_val(plist_t node, double *out)
{
  plist_type t;

  if (!node)
    return -1;
  t = plist_get_node_type(node);
  if (t == PLIST_REAL)
    {
      plist_get_real_val(node, out);
      return 0;
    }
  if (t == PLIST_UINT)
    {
      uint64_t u = 0;
      plist_get_uint_val(node, &u);
      *out = (double)u;
      return 0;
    }
  if (t == PLIST_STRING)
    {
      char *s = NULL;
      char *end = NULL;
      double v;
      plist_get_string_val(node, &s);
      if (!s)
	return -1;
      v = strtod(s, &end);
      if (end == s)
	{
	  free(s);
	  return -1;
	}
      free(s);
      *out = v;
      return 0;
    }
  return -1;
}

/* Recursively search a plist for a "volume"-named key with a numeric value.
 * Returns 0 and sets *out to the RAW figure (not yet normalized) on success. */
static int
plist_find_volume(plist_t node, double *out)
{
  plist_type t;

  if (!node)
    return -1;
  t = plist_get_node_type(node);
  if (t == PLIST_DICT)
    {
      plist_dict_iter it = NULL;
      char *key = NULL;
      plist_t val = NULL;
      int found = -1;

      plist_dict_new_iter(node, &it);
      if (!it)
	return -1;
      for (;;)
	{
	  plist_dict_next_item(node, it, &key, &val);
	  if (!val)
	    break;
	  if (key_is_volume(key) && plist_number_val(val, out) == 0)
	    {
	      free(key);
	      found = 0;
	      break;
	    }
	  free(key);
	  key = NULL;
	  if (plist_find_volume(val, out) == 0)
	    {
	      found = 0;
	      break;
	    }
	}
      free(it);
      return found;
    }
  if (t == PLIST_ARRAY)
    {
      uint32_t n = plist_array_get_size(node);
      uint32_t i;
      for (i = 0; i < n; i++)
	if (plist_find_volume(plist_array_get_item(node, i), out) == 0)
	  return 0;
    }
  return -1;
}

/* For an event that is neither a text volume line nor a known transport command:
 * if it carries a bplist, return its human-readable XML in *xml_out (caller
 * frees) so a live test reveals the exact format, and — best effort — pull a
 * normalized 0..1 volume out of it. Returns 0 if a volume was found. */
static int
event_bplist_volume(const uint8_t *in, size_t in_len, double *out, char **xml_out)
{
  uint8_t *body;
  size_t body_len;
  plist_t root = NULL;
  int ret = -1;

  if (xml_out)
    *xml_out = NULL;
  if (body_find(&body, &body_len, (uint8_t *)in, in_len) < 0)
    return -1;
  plist_from_bin((char *)body, (uint32_t)body_len, &root);
  if (!root)
    return -1;

  if (xml_out)
    {
      uint32_t xlen = 0;
      plist_to_xml(root, xml_out, &xlen);
    }
  if (plist_find_volume(root, out) == 0)
    {
      *out = volume_normalize(*out);
      ret = 0;
    }

  plist_free(root);
  return ret;
}


/* --------------------------- Message handling ----------------------------- */

// [AirPlayEngine vendored change 2026-11-17] From upstream 8ed84f2b: play and
// paus both toggled, so a remote with a stale state did the opposite of what
// was asked; now only plps toggles. player_get_status reports PLAY_PLAYING
// while the host is writing audible audio (shims/player.c). Not ported:
// upstream's start after next/prev, because here start fires the Mac's
// play/pause toggle and would pause the track it just skipped to. dvlc goes to
// the app instead of upstream's player_volume_setraw_speaker.
static void
handle_event(struct airplay_events_client *client, enum airplay_events event, double volume)
{
  struct player_status status;

  switch (event)
    {
      case AIRPLAY_EVENT_PLAY:
	player_get_status(&status);
	if (status.status != PLAY_PLAYING)
	  player_playback_start();
	break;
      case AIRPLAY_EVENT_PAUSE:
	player_get_status(&status);
	if (status.status == PLAY_PLAYING)
	  player_playback_pause();
	break;
      case AIRPLAY_EVENT_TOGGLE:
	player_get_status(&status);
	if (status.status == PLAY_PLAYING)
	  player_playback_pause();
	else
	  player_playback_start();
	break;
      case AIRPLAY_EVENT_NEXT:
	player_playback_next();
	break;
      case AIRPLAY_EVENT_PREV:
	player_playback_prev();
	break;
      case AIRPLAY_EVENT_VOLUME:
	DPRINTF(E_INFO, L_AIRPLAY, "'%s' changed its volume to %.3f (0..1)\n", client->name, volume);
	airplayengine_remote_fire(client->device_id, AIRPLAYENGINE_REMOTE_VOLUME, volume);
	break;
      default:
	return;
    }
}

static int
respond(struct airplay_events_client *client)
{
  struct evbuffer *response;
  struct evbuffer *encrypted;
  uint8_t *plain;
  size_t plain_len;
  int ret;

  CHECK_NULL(L_AIRPLAY, response = evbuffer_new());
  response_create_from_raw(response, NULL, 0, 0, NULL);

  plain = evbuffer_pullup(response, -1);
  plain_len = evbuffer_get_length(response);

  CHECK_NULL(L_AIRPLAY, encrypted = evbuffer_new());

  ret = buffer_encrypt(encrypted, plain, plain_len, client->cipher_ctx);
  if (ret < 0)
    {
      DPRINTF(E_WARN, L_AIRPLAY, "Could not encrypt AirPlay event data response: %s\n", pair_cipher_errmsg(client->cipher_ctx));
      evbuffer_free(encrypted);
      evbuffer_free(response);
      return -1;
    }

  do
    {
      ret = evbuffer_write(encrypted, client->fd);
      if (ret <= 0)
        goto error;
    } while (evbuffer_get_length(encrypted) > 0);

  evbuffer_free(encrypted);
  evbuffer_free(response);
  return 0;

 error:
  evbuffer_free(encrypted);
  evbuffer_free(response);
  return -1;
}

// [AirPlayEngine vendored change 2026-11-17] The parse and dispatch half of
// what was incoming_cb, for ONE complete message (the caller reassembles and
// answers). Entry 7's order is kept: the text `volume:` line, then the bplist
// transport command, then the best-effort bplist volume search.
static void
message_handle(struct airplay_events_client *client, uint8_t *plain, size_t plain_len)
{
  enum airplay_events event;
  double volume = 0.0;
  int ret;

  // 1) The receiver reporting a change to its OWN volume (SET_PARAMETER
  //    volume: <dB>). Route it to the app so that speaker's slider follows the
  //    knob.
  if (volume_parse(plain, plain_len, &volume) == 0)
    {
      DPRINTF(E_INFO, L_AIRPLAY, "'%s' set its own volume to %.3f (0..1)\n", client->name, volume);
      airplayengine_remote_fire(client->device_id, AIRPLAYENGINE_REMOTE_VOLUME, volume);
      return;
    }

  // 2) A transport command or dvlc (bplist sendMediaRemoteCommand).
  ret = rtsp_parse(&event, &volume, plain, plain_len);
  if (ret == 0)
    {
      handle_event(client, event, volume);
      return;
    }

  // 3) Neither a text volume line nor a sendMediaRemoteCommand. Best effort:
  //    many receivers report their own volume as a bplist rather than a text
  //    `volume:` line. Pull a volume out of it if we can, and ALWAYS log the
  //    plist's structure (readable XML at the always-on level) so a live test
  //    reveals the exact format of anything we don't yet handle.
  char *xml = NULL;
  int vret = event_bplist_volume(plain, plain_len, &volume, &xml);

  if (xml)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Unhandled AirPlay event from '%s' (%zu bytes), plist:\n%s\n", client->name, plain_len, xml);
      free(xml);
    }
  else
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Unhandled AirPlay event from '%s' (%zu bytes, no plist body)\n", client->name, plain_len);
    }
  DHEXDUMP(E_DBG, L_AIRPLAY, plain, plain_len, "Unhandled AirPlay event\n");

  if (vret == 0)
    {
      DPRINTF(E_INFO, L_AIRPLAY, "Best-effort: '%s' volume -> %.3f (0..1)\n", client->name, volume);
      airplayengine_remote_fire(client->device_id, AIRPLAYENGINE_REMOTE_VOLUME, volume);
    }
}

// [AirPlayEngine vendored change 2026-11-17] Reassembly (upstream f90d4bae)
// runs before any parsing, so no path sees half a message, and every complete
// message is answered, known or not (upstream 8ed84f2b: an Apple sender always
// answers, or the device may consider the channel dead). Returns the number of
// messages answered, or -1 if an answer could not be sent.
static int
pending_process(struct airplay_events_client *client, int (*answer)(struct airplay_events_client *))
{
  uint8_t *plain;
  size_t plain_len;
  size_t msg_len;
  int answered = 0;
  int ret;

  while ((plain_len = evbuffer_get_length(client->pending)) > 0)
    {
      plain = evbuffer_pullup(client->pending, -1);

      ret = rtsp_incomplete(plain, plain_len, &msg_len);
      if (ret > 0)
	{
	  DPRINTF(E_DBG, L_AIRPLAY, "Incomplete AirPlay event (%zu bytes so far), waiting for more data\n", plain_len);
	  break;
	}
      else if (ret < 0)
	{
	  DPRINTF(E_WARN, L_AIRPLAY, "Discarding oversized AirPlay event from '%s' (%zu bytes)\n", client->name, plain_len);
	  evbuffer_drain(client->pending, -1);
	  break;
	}

      message_handle(client, plain, msg_len);
      evbuffer_drain(client->pending, msg_len);

      if (answer(client) < 0)
	{
	  DPRINTF(E_WARN, L_AIRPLAY, "Could not send AirPlay event response\n");
	  return -1;
	}
      answered++;
    }

  return answered;
}

static void
incoming_cb(int fd, short what, void *arg)
{
  struct airplay_events_client *client = arg;
  int ret;

  DPRINTF(E_DBG, L_AIRPLAY, "AirPlay event from '%s'\n", client->name);

  ret = evbuffer_read(client->incoming, fd, -1);
  if (ret == 0)
    {
      DPRINTF(E_DBG, L_AIRPLAY, "'%s' disconnected from the event channel\n", client->name);
      goto disconnect;
    }
  else if (ret < 0)
    {
      DPRINTF(E_WARN, L_AIRPLAY, "AirPlay event connection to '%s' returned an error\n", client->name);
      goto disconnect;
    }

  ret = buffer_decrypt(client->pending, client->incoming, client->cipher_ctx);
  if (ret < 0)
    {
      DPRINTF(E_WARN, L_AIRPLAY, "Could not decrypt incoming AirPlay event data: %s\n", pair_cipher_errmsg(client->cipher_ctx));
      goto disconnect;
    }

  // [AirPlayEngine vendored change 2026-11-17] Parse, dispatch and answer moved
  // into pending_process (reassembly, upstream f90d4bae).
  if (pending_process(client, respond) < 0)
    goto disconnect;

  return;

 disconnect:
  client_remove(client);
  return;
}

/* [AirPlayEngine vendored change 2026-11-17] TEST SEAM, not a shipping API (see
 * engine_bridge.h). One client with no socket and no cipher; its answers are
 * counted instead of sent. */
static struct airplay_events_client *test_client;

static int
test_answer(struct airplay_events_client *client)
{
  return 0;
}

int
airplay_events_test_feed(uint64_t device_id, const uint8_t *data, size_t len)
{
  if (!test_client)
    {
      CHECK_NULL(L_AIRPLAY, test_client = calloc(1, sizeof(struct airplay_events_client)));
      CHECK_NULL(L_AIRPLAY, test_client->name = strdup("test"));
      CHECK_NULL(L_AIRPLAY, test_client->incoming = evbuffer_new());
      CHECK_NULL(L_AIRPLAY, test_client->pending = evbuffer_new());
      test_client->fd = -1;
    }

  test_client->device_id = device_id;
  evbuffer_add(test_client->pending, data, len);
  return pending_process(test_client, test_answer);
}

void
airplay_events_test_reset(void)
{
  client_free(test_client);
  test_client = NULL;
}

/* -------------------- Event loop (thread: airplay events ) ---------------- */

static void *
airplay_events(void *arg)
{

  thread_setname("airplay events");

  event_base_dispatch(evbase);

  pthread_exit(NULL);
}


/* ------------------------------- Interface -------------------------------- */

int
airplay_events_listen(const char *name, uint64_t device_id, const char *address, unsigned short port, const uint8_t *key, size_t key_len)
{
  int fd;
  int ret;

  fd = net_connect(address, port, SOCK_STREAM, "AirPlay events");
  if (fd < 0)
    {
      return -1;
    }

  ret = client_add(name, device_id, fd, key, key_len);
  if (ret < 0)
    {
      /* client_add's error path already ran client_free(), which now closes
       * fd itself -- closing it again here would double-close (a race with
       * any thread that has since reopened the same fd number). */
      return -1;
    }

  return fd;
}

/* Thread: main */
int
airplay_events_init(void)
{
  int ret;

  CHECK_NULL(L_AIRPLAY, evbase = event_base_new());
  CHECK_NULL(L_AIRPLAY, cmdbase = commands_base_new(evbase, NULL));

  ret = pthread_create(&thread_id, NULL, airplay_events, NULL);
  if (ret < 0)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Could not spawn AirPlay events thread: %s\n", strerror(errno));

      goto error;
    }

  return 0;

 error:
  airplay_events_deinit();
  return -1;
}

/* Thread: main */
void
airplay_events_deinit(void)
{
  int ret;

  commands_base_destroy(cmdbase);

  ret = pthread_join(thread_id, NULL);
  if (ret != 0)
    {
      DPRINTF(E_LOG, L_AIRPLAY, "Could not join AirPlay events thread: %s\n", strerror(errno));
      return;
    }

  while (airplay_events_clients)
    {
      client_remove(airplay_events_clients);
    }

  event_base_free(evbase);
}
