/*
 * Désactive copy_file_range() pour les programmes du conteneur - AzurHOSTS
 *
 * Sur certains montages NFS 4.2, la copie côté serveur ne se termine jamais dès
 * que le fichier atteint quelques Mo : PHP reste figé, sans erreur. En répondant
 * "non supporté", PHP lit et écrit le fichier lui-même, ce qui fonctionne partout.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <sys/types.h>
#include <unistd.h>

ssize_t copy_file_range(int in, off_t *in_off, int out, off_t *out_off, size_t len, unsigned flags)
{
    (void)in; (void)in_off; (void)out; (void)out_off; (void)len; (void)flags;
    errno = ENOSYS;
    return -1;
}
