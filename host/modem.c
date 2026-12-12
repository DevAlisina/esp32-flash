#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

typedef int (*ioctl_fn)(int, unsigned long, ...);
static int modem_bits = TIOCM_CTS | TIOCM_DSR | TIOCM_CAR;

static int adapter_fd(int fd)
{
    const char *path = getenv("ESP32_SERIAL_TTY");
    struct stat target, current;
    return path && stat(path, &target) == 0 && fstat(fd, &current) == 0 &&
           S_ISCHR(current.st_mode) && current.st_rdev == target.st_rdev;
}

int tcsetattr(int fd, int action, const struct termios *settings)
{
    typedef int (*tcsetattr_fn)(int, int, const struct termios *);
    tcsetattr_fn original = (tcsetattr_fn)dlsym(RTLD_NEXT, "tcsetattr");
    if (!original) { errno = ENOSYS; return -1; }
    if (!settings || !adapter_fd(fd)) return original(fd, action, settings);

    /* The PTY transports binary UART frames; retain baud and framing
     * while disabling terminal input and output processing. */
    struct termios raw = *settings;
    tcflag_t framing = raw.c_cflag;
    cfmakeraw(&raw);
    raw.c_cflag = framing;
    return original(fd, action, &raw);
}

static int publish(int bits)
{
    const char *path = getenv("ESP32_MODEM_SOCKET");
    if (!path) { errno = EINVAL; return -1; }
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    size_t len = __builtin_strlen(path);
    if (len >= sizeof(address.sun_path)) { errno = ENAMETOOLONG; return -1; }
    __builtin_memcpy(address.sun_path, path, len + 1);
    int sock = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (sock < 0) return -1;
    uint8_t flags = ((bits & TIOCM_DTR) ? 1 : 0) | ((bits & TIOCM_RTS) ? 2 : 0);
    ssize_t sent = sendto(sock, &flags, sizeof(flags), 0,
                          (struct sockaddr *)&address, sizeof(address));
    int saved = errno;
    close(sock);
    errno = saved;
    return sent == sizeof(flags) ? 0 : -1;
}

int ioctl(int fd, unsigned long request, ...)
{
    va_list ap;
    va_start(ap, request);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    if ((request == TIOCMGET || request == TIOCMSET ||
         request == TIOCMBIS || request == TIOCMBIC) && adapter_fd(fd)) {
        if (!arg) { errno = EFAULT; return -1; }
        int *value = arg;
        if (request == TIOCMGET) { *value = modem_bits; return 0; }
        int next = request == TIOCMSET ? *value :
                   request == TIOCMBIS ? modem_bits | *value : modem_bits & ~*value;
        if (((next ^ modem_bits) & (TIOCM_DTR | TIOCM_RTS)) && publish(next) < 0)
            return -1;
        modem_bits = next;
        return 0;
    }
    ioctl_fn original = (ioctl_fn)dlsym(RTLD_NEXT, "ioctl");
    if (!original) { errno = ENOSYS; return -1; }
    return original(fd, request, arg);
}
