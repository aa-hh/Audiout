// SPDX-License-Identifier: MIT
#ifndef __AIRPTP_H__
#define __AIRPTP_H__

#include <inttypes.h>

/* libairptp supports three modes of operation:
 * - Running a shared, standalone ptp daemon. In this case you will bind the ptp
 *   ports with airptp_daemon_bind() and then start with airptp_daemon_start()
 *   where is_shared is true.
 * - Running a private ptp daemon. You still bind and start (with is_shared
 *   false), but other processes using libairptpd won't be able to find it.
 * - As a library facilitating making requests to a ptp daemon, shared or
 *   private.
 */

struct airptp_handle;

struct airptp_callbacks
{
  // Optional - set name of thread
  void (*thread_name_set)(const char *name);

  // Debugging
  void (*hexdump)(const char *msg, uint8_t *data, size_t data_len);
  void (*logmsg)(const char *fmt, ...);
};

void
airptp_callbacks_register(struct airptp_callbacks *cb);

// Returns a handle if it was possible to bind to port 319 and 320. This
// normally requires root privilies. If node is non-NULL will bind to that
// specific address.
struct airptp_handle *
airptp_daemon_bind(const char *node);

// Starts a PTP daemon. Ports must have been bound already. Starting the daemon
// does not require privileges.
int
airptp_daemon_start(struct airptp_handle *hdl, uint64_t clock_id_seed, bool is_shared);

// Returns a handle if the host is running a compatible airptp daemon.
struct airptp_handle *
airptp_daemon_find(void);

int
airptp_peer_add(uint32_t *peer_id, const char *addr, struct airptp_handle *hdl);

void
airptp_peer_remove(uint32_t peer_id, struct airptp_handle *hdl);

// Number of peers seen within the staleness window (15s) - i.e. peers a
// client registered via airptp_peer_add() and/or that are actively sending
// PTP traffic. Only valid on a daemon handle (bind+start); returns -1 for a
// client (find()'d) handle. Safe to call from any thread. Note the count
// only decays between add/del calls when the daemon runs is_shared (the
// shared-mem heartbeat drives the refresh); a daemon whose peers have all
// gone stale reports 0 even though they are not physically pruned until the
// next peer add. Intended use: an on-demand daemon polling for idleness so
// it can exit and release ports 319/320.
int
airptp_peer_active_count(struct airptp_handle *hdl);

// [AirPlayEngine vendored change 2026-12-28]
// Advances every 5 s while a shared daemon's event loop is alive.
unsigned int
airptp_daemon_loop_ticks(struct airptp_handle *hdl);

// Frees ressources (incl. stops daemon if relevant)
void
airptp_end(struct airptp_handle *hdl);

// exit_cb?

int
airptp_clock_id_get(uint64_t *clock_id, struct airptp_handle *hdl);

const char *
airptp_errmsg_get(void);

// By default airptp uses ports 319 and 320 as set by the standard, but for
// testing you can override that here.
void
airptp_ports_override(unsigned short event_port, unsigned short general_port);

// By default airptp publishes its shared clock state under the name
// /airptp_shm, but for testing you can override that here - e.g. so an
// unprivileged test process doesn't collide with a real, root-owned daemon
// of the same name already running on the host. Must be called before
// airptp_daemon_bind()/airptp_daemon_start()/airptp_daemon_find().
void
airptp_shm_name_override(const char *name);

#endif // __AIRPTP_H__
