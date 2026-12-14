/* Dropbear build options for the radio (copied to the source tree as localoptions.h by scripts/build-all.sh,
 * stage dropbear). SSH is only for the owner's debugging rounds, only while the SD-card test runs, only on the
 * access point's address, keys only (docs/WCPTEST8-STEPS.md "SSH"). Everything not needed for that is left out.
 * Everything here overrides default_options.h of the pinned release (scripts/fetch-deps.sh). */

/* Keys only. Password (and PAM) login is not compiled in at all, so no runtime option can turn it on.
 * (Dropbear's -s/-g options exist only when password login is compiled in, so run.sh does not pass them.) */
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define DROPBEAR_SVR_PAM_AUTH 0
#define DROPBEAR_SVR_PUBKEY_AUTH 1
/* No per-key options (command=, from=, ...): run.sh only accepts bare key lines anyway. */
#define DROPBEAR_SVR_PUBKEY_OPTIONS 0

/* Host and user key types: ed25519 (the default host key), ECDSA and RSA (for older laptops). No DSS. */
#define DROPBEAR_ED25519 1
#define DROPBEAR_ECDSA 1
#define DROPBEAR_RSA 1
#define DROPBEAR_DSS 0
/* No hardware security keys (sk-*): run.sh does not accept those lines. */
#define DROPBEAR_SK_KEYS 0

/* Forwarding: only local TCP forwarding is compiled in (ssh -L, to look at a port on the radio), and run.sh
 * switches even that off at run time (-j -k); a later debugging round can drop -j there. The radio never opens
 * ports for the laptop (no -R), no agent or X11 forwarding, no Unix-socket forwarding. */
#define DROPBEAR_SVR_LOCALTCPFWD 1
#define DROPBEAR_SVR_REMOTETCPFWD 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SVR_REMOTESTREAMFWD 0
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_X11FWD 0

/* A plain listening server started by run.sh (no inetd). No re-exec per connection: one static binary on an
 * old kernel, fewer moving parts (dropbear would fall back by itself if fexecve failed). */
#define NON_INETD_MODE 1
#define INETD_MODE 0
#define DROPBEAR_REEXEC 0

/* No SFTP server on the radio (and none is shipped); files are read with  ssh root@... 'cat FILE' > FILE. */
#define DROPBEAR_SFTPSERVER 0
#define DO_MOTD 0

/* The radio's own programs and ours on the shell's PATH. */
#define DEFAULT_ROOT_PATH "/usr/sbin:/usr/bin:/sbin:/bin:/opt/wcp"

/* Fewer guesses per connection (run.sh also passes -T 3). */
#define MAX_AUTH_TRIES 3
