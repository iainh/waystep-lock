/* Preloaded into waystep-lock by lock-test.sh: PAM reads its services
 * from $WAYSTEP_LOCK_TEST_PAMDIR instead of /etc/pam.d, so the test never
 * checks a password against the real account, where pam_faillock counts
 * its wrong passwords, and never claims the real fingerprint reader.
 * Needs Linux-PAM 1.4 or newer for pam_start_confdir. */
#include <security/pam_appl.h>
#include <stdlib.h>

int pam_start(const char *service, const char *user,
	      const struct pam_conv *conv, pam_handle_t **pamh)
{
	return pam_start_confdir(service, user, conv,
				 getenv("WAYSTEP_LOCK_TEST_PAMDIR"), pamh);
}
