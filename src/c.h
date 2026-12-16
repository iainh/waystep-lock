/* C headers for @import("c"), translated by build.zig. The toolkit
 * uses the same module; wstk-client.h has the headers it needs. */
#include "wstk-client.h"
#include <signal.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/eventfd.h>
#include <pthread.h>
#include <security/pam_appl.h>
#include "ext-session-lock-v1-client-protocol.h"
#include "xdg-output-unstable-v1-client-protocol.h"
