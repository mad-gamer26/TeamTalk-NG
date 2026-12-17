# Bugs found in the old ngmon

Found by the conformance suite. The new service does what ngmon's own
code and comments intended; the tests check that, and skip the assertion
when run against the old binary (`conformance::old_bug`).

1. **"Lost the server" notifications on every retry** (live since the push
   code). ngmon means to tell a device once, a minute after the monitor
   lost a logged-in server (hub.rs `check_still_down`; `notify` says
   "Connection changes are only pushed by `check_still_down`, never as they
   happen"). But `notify` only skips Connection events while the status is
   logged_in, so every Disconnected status that's recorded is pushed at
   once: when the server goes, and again after each failed reconnect (2, 4,
   8, 16, 32 s, then every 60 s), for as long as it's down. A kick also
   pushes "lost the server: Logged out by the server" beside the kick's own
   notification. Seen 2026-11-18: 7 notifications in 70 s for one outage.
