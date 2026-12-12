#include <jni.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static char **strings(JNIEnv *env, jobjectArray array)
{
    jsize n = (*env)->GetArrayLength(env, array);
    char **result = calloc((size_t)n + 1, sizeof(char *));
    if (!result) return NULL;
    for (jsize i = 0; i < n; ++i) {
        jstring item = (*env)->GetObjectArrayElement(env, array, i);
        const char *value = (*env)->GetStringUTFChars(env, item, NULL);
        if (value) {
            size_t len = __builtin_strlen(value) + 1;
            result[i] = malloc(len);
            if (result[i]) __builtin_memcpy(result[i], value, len);
            (*env)->ReleaseStringUTFChars(env, item, value);
        }
        (*env)->DeleteLocalRef(env, item);
        if (!result[i]) {
            for (jsize j = 0; j < i; ++j) free(result[j]);
            free(result);
            return NULL;
        }
    }
    return result;
}
static void release(char **values)
{
    if (!values) return;
    for (size_t i = 0; values[i]; ++i) free(values[i]);
    free(values);
}

JNIEXPORT jint JNICALL Java_org_espflash_integration_Runner_spawn(
    JNIEnv *env, jclass type, jint usb, jobjectArray args, jobjectArray environment,
    jstring output, jint timeout)
{
    (void)type;
    char **argv = strings(env, args), **envp = strings(env, environment);
    const char *path = (*env)->GetStringUTFChars(env, output, NULL);
    int rc = ENOMEM, duplicate = -1;
    posix_spawn_file_actions_t actions;
    if (!argv || !envp || !path) goto done;
    duplicate = fcntl(usb, F_DUPFD_CLOEXEC, 200);
    if (duplicate < 0) { rc = errno; goto done; }
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) goto done;
    rc = posix_spawn_file_actions_adddup2(&actions, duplicate, 198);
    if (!rc) rc = posix_spawn_file_actions_addclose(&actions, duplicate);
    if (!rc) rc = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, path,
                                                    O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (!rc) rc = posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    if (!rc) {
        pid_t child;
        rc = posix_spawn(&child, argv[0], &actions, NULL, argv, envp);
        if (!rc) {
            struct timespec begin, now, delay = {0, 100000000};
            clock_gettime(CLOCK_MONOTONIC, &begin);
            for (;;) {
                int status;
                pid_t waited = waitpid(child, &status, WNOHANG);
                if (waited == child) {
                    rc = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
                    break;
                }
                if (waited < 0 && errno != EINTR) { rc = errno; break; }
                clock_gettime(CLOCK_MONOTONIC, &now);
                if (now.tv_sec - begin.tv_sec >= timeout) {
                    kill(child, SIGKILL);
                    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
                    rc = 124;
                    break;
                }
                nanosleep(&delay, NULL);
            }
        }
    }
    posix_spawn_file_actions_destroy(&actions);
done:
    if (duplicate >= 0) close(duplicate);
    if (path) (*env)->ReleaseStringUTFChars(env, output, path);
    release(argv);
    release(envp);
    return rc;
}
