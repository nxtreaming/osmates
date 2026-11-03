import os

// Nothing of Remote is on until the helper serves something, so each start ends here with status 0, which KeepAlive
// leaves alone (ADR-0093 point 4).
Logger(subsystem: "com.osmates.OSMates", category: "remote").notice("osmates-remoted has nothing to serve")
