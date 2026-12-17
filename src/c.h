/* C headers for @import("c"), translated by build.zig. The toolkit
 * uses the same module; wstk-lock.h has the headers it and the lock
 * display need. */
#include "wstk-lock.h"
#include <signal.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/eventfd.h>
#include <sys/wait.h>
#include <pthread.h>
#include <security/pam_appl.h>
