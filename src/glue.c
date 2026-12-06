#include <android/native_activity.h>
#include <android/native_window.h>
#include <android/input.h>
#include <android/looper.h>
#include <fcntl.h>
#include <jni.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

extern void* asm_main_thread(void* arg);

static ANativeActivity* g_activity = NULL;
static int g_pipe_fd[2] = {-1, -1};
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static ANativeWindow* g_pending_win = NULL;
static AInputQueue* g_pending_inp = NULL;
static uint32_t g_ack_seq = 0;

enum {
    CMD_SET_WIN = 1,
    CMD_CLR_WIN = 2,
    CMD_SET_INP = 3,
    CMD_CLR_INP = 4,
    CMD_DESTROY = 5,
    CMD_REDRAW  = 6
};

static void send_cmd(uint8_t cmd, int wait_ack) {
    pthread_mutex_lock(&g_lock);
    uint32_t target = g_ack_seq + 1;
    if (g_pipe_fd[1] >= 0) {
        (void)write(g_pipe_fd[1], &cmd, 1);
    }
    if (wait_ack) {
        while (g_ack_seq < target) {
            pthread_cond_wait(&g_cond, &g_lock);
        }
    }
    pthread_mutex_unlock(&g_lock);
}

int glue_get_pipe_fd(void) {
    return g_pipe_fd[0];
}

ANativeWindow* glue_ack_window(int is_set) {
    pthread_mutex_lock(&g_lock);
    ANativeWindow* w = is_set ? g_pending_win : NULL;
    g_ack_seq++;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
    return w;
}

AInputQueue* glue_ack_input(int is_set) {
    pthread_mutex_lock(&g_lock);
    AInputQueue* q = is_set ? g_pending_inp : NULL;
    g_ack_seq++;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
    return q;
}

void glue_ack_cmd(void) {
    pthread_mutex_lock(&g_lock);
    g_ack_seq++;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
}

static void on_win_created(ANativeActivity* act, ANativeWindow* win) {
    (void)act;
    pthread_mutex_lock(&g_lock);
    g_pending_win = win;
    pthread_mutex_unlock(&g_lock);
    send_cmd(CMD_SET_WIN, 1);
}

static void on_win_destroyed(ANativeActivity* act, ANativeWindow* win) {
    (void)act; (void)win;
    send_cmd(CMD_CLR_WIN, 1);
}

static void on_win_redraw(ANativeActivity* act, ANativeWindow* win) {
    (void)act; (void)win;
    send_cmd(CMD_REDRAW, 0);
}

static void on_inp_created(ANativeActivity* act, AInputQueue* queue) {
    (void)act;
    pthread_mutex_lock(&g_lock);
    g_pending_inp = queue;
    pthread_mutex_unlock(&g_lock);
    send_cmd(CMD_SET_INP, 1);
}

static void on_inp_destroyed(ANativeActivity* act, AInputQueue* queue) {
    (void)act; (void)queue;
    send_cmd(CMD_CLR_INP, 1);
}

static void on_destroy(ANativeActivity* act) {
    (void)act;
    send_cmd(CMD_DESTROY, 1);
    if (g_pipe_fd[0] >= 0) close(g_pipe_fd[0]);
    if (g_pipe_fd[1] >= 0) close(g_pipe_fd[1]);
    g_pipe_fd[0] = g_pipe_fd[1] = -1;
}

__attribute__((visibility("default")))
void ANativeActivity_onCreate(ANativeActivity* activity, void* savedState, size_t savedStateSize) {
    (void)savedState;
    (void)savedStateSize;
    g_activity = activity;

    activity->callbacks->onNativeWindowCreated = on_win_created;
    activity->callbacks->onNativeWindowDestroyed = on_win_destroyed;
    activity->callbacks->onNativeWindowRedrawNeeded = on_win_redraw;
    activity->callbacks->onInputQueueCreated = on_inp_created;
    activity->callbacks->onInputQueueDestroyed = on_inp_destroyed;
    activity->callbacks->onDestroy = on_destroy;

    if (pipe(g_pipe_fd) == 0) {
        pthread_t th;
        if (pthread_create(&th, NULL, asm_main_thread, NULL) == 0) {
            pthread_detach(th);
        }
    }
}

/* --- Minimal JNI & OS Bridges called from src/main.s --- */

void jni_show_keyboard(int show) {
    if (!g_activity) return;
    if (show) {
        ANativeActivity_showSoftInput(g_activity, ANATIVEACTIVITY_SHOW_SOFT_INPUT_FORCED);
    } else {
        ANativeActivity_hideSoftInput(g_activity, 0);
    }
}

const char* jni_get_data_dir(void) {
    if (!g_activity) return "/data/local/tmp";
    if (g_activity->externalDataPath && g_activity->externalDataPath[0])
        return g_activity->externalDataPath;
    if (g_activity->internalDataPath && g_activity->internalDataPath[0])
        return g_activity->internalDataPath;
    return "/data/local/tmp";
}

int jni_spawn_thread(void* (*fn)(void*), void* arg) {
    pthread_t th;
    if (pthread_create(&th, NULL, fn, arg) != 0) return -1;
    pthread_detach(th);
    return 0;
}

static JNIEnv* jni_attach(int* attached) {
    *attached = 0;
    if (!g_activity || !g_activity->vm) return NULL;
    JavaVM* vm = g_activity->vm;
    JNIEnv* env = NULL;
    jint r = (*vm)->GetEnv(vm, (void**)&env, JNI_VERSION_1_6);
    if (r == JNI_EDETACHED) {
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) == 0) {
            *attached = 1;
        } else {
            return NULL;
        }
    } else if (r != JNI_OK) {
        return NULL;
    }
    return env;
}

static void jni_detach(int attached) {
    if (attached && g_activity && g_activity->vm) {
        (*g_activity->vm)->DetachCurrentThread(g_activity->vm);
    }
}

static jobject open_http_conn(JNIEnv* env, const char* url_str, int* out_code) {
    jclass cls_url = (*env)->FindClass(env, "java/net/URL");
    jmethodID mid_url_init = (*env)->GetMethodID(env, cls_url, "<init>", "(Ljava/lang/String;)V");
    jmethodID mid_open = (*env)->GetMethodID(env, cls_url, "openConnection", "()Ljava/net/URLConnection;");

    jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
    jmethodID mid_ct = (*env)->GetMethodID(env, cls_conn, "setConnectTimeout", "(I)V");
    jmethodID mid_rt = (*env)->GetMethodID(env, cls_conn, "setReadTimeout", "(I)V");
    jmethodID mid_red = (*env)->GetMethodID(env, cls_conn, "setInstanceFollowRedirects", "(Z)V");
    jmethodID mid_hdr = (*env)->GetMethodID(env, cls_conn, "setRequestProperty", "(Ljava/lang/String;Ljava/lang/String;)V");
    jmethodID mid_code = (*env)->GetMethodID(env, cls_conn, "getResponseCode", "()I");
    jmethodID mid_gethdr = (*env)->GetMethodID(env, cls_conn, "getHeaderField", "(Ljava/lang/String;)Ljava/lang/String;");
    jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");

    jstring cur_url = (*env)->NewStringUTF(env, url_str);
    jobject conn = NULL;

    for (int hop = 0; hop < 5; hop++) {
        jobject url = (*env)->NewObject(env, cls_url, mid_url_init, cur_url);
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); return NULL; }

        conn = (*env)->CallObjectMethod(env, url, mid_open);
        if ((*env)->ExceptionCheck(env) || !conn) { (*env)->ExceptionClear(env); return NULL; }

        (*env)->CallVoidMethod(env, conn, mid_ct, 8000);
        (*env)->CallVoidMethod(env, conn, mid_rt, 12000);
        (*env)->CallVoidMethod(env, conn, mid_red, JNI_TRUE);

        jstring k_ua = (*env)->NewStringUTF(env, "User-Agent");
        jstring v_ua = (*env)->NewStringUTF(env, "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/120.0 Mobile Safari/537.36");
        (*env)->CallVoidMethod(env, conn, mid_hdr, k_ua, v_ua);

        jstring k_ac = (*env)->NewStringUTF(env, "Accept");
        jstring v_ac = (*env)->NewStringUTF(env, "application/json,text/html,*/*");
        (*env)->CallVoidMethod(env, conn, mid_hdr, k_ac, v_ac);

        int code = (*env)->CallIntMethod(env, conn, mid_code);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
            (*env)->CallVoidMethod(env, conn, mid_disc);
            return NULL;
        }
        *out_code = code;

        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
            jstring k_loc = (*env)->NewStringUTF(env, "Location");
            jstring loc = (jstring)(*env)->CallObjectMethod(env, conn, mid_gethdr, k_loc);
            (*env)->CallVoidMethod(env, conn, mid_disc);
            if (!loc) return NULL;
            cur_url = loc;
            conn = NULL;
            continue;
        }
        return conn;
    }
    return NULL;
}

int jni_http_get(const char* url_str, char* out_buf, int max_len) {
    if (!url_str || !out_buf || max_len <= 1) return -1;
    out_buf[0] = 0;

    int attached = 0;
    JNIEnv* env = jni_attach(&attached);
    if (!env) return -1;

    if ((*env)->PushLocalFrame(env, 32) < 0) {
        jni_detach(attached);
        return -1;
    }

    int total = -1;
    int code = 0;
    jobject conn = open_http_conn(env, url_str, &code);
    if (conn && code >= 200 && code < 400) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_is = (*env)->GetMethodID(env, cls_conn, "getInputStream", "()Ljava/io/InputStream;");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");
        jobject is = (*env)->CallObjectMethod(env, conn, mid_is);
        if ((*env)->ExceptionCheck(env) || !is) {
            (*env)->ExceptionClear(env);
        } else {
            jclass cls_is = (*env)->FindClass(env, "java/io/InputStream");
            jmethodID mid_read = (*env)->GetMethodID(env, cls_is, "read", "([B)I");
            jmethodID mid_close = (*env)->GetMethodID(env, cls_is, "close", "()V");
            jbyteArray jbuf = (*env)->NewByteArray(env, 8192);
            total = 0;
            while (total < max_len - 1) {
                jint n = (*env)->CallIntMethod(env, is, mid_read, jbuf);
                if ((*env)->ExceptionCheck(env)) {
                    (*env)->ExceptionClear(env);
                    break;
                }
                if (n <= 0) break;
                int avail = (max_len - 1) - total;
                int copy = (n < avail) ? n : avail;
                (*env)->GetByteArrayRegion(env, jbuf, 0, copy, (jbyte*)(out_buf + total));
                total += copy;
            }
            out_buf[total] = 0;
            (*env)->CallVoidMethod(env, is, mid_close);
            if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        }
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    } else if (conn) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }

    (*env)->PopLocalFrame(env, NULL);
    jni_detach(attached);
    return total;
}

int jni_download_file(const char* url_str, const char* dest_path,
                      volatile int* pct_out, volatile int* dl_kb_out, volatile int* tot_kb_out) {
    if (!url_str || !dest_path) return -1;
    int attached = 0;
    JNIEnv* env = jni_attach(&attached);
    if (!env) return -1;

    if ((*env)->PushLocalFrame(env, 32) < 0) {
        jni_detach(attached);
        return -1;
    }

    int result = -1;
    int code = 0;
    jobject conn = open_http_conn(env, url_str, &code);
    if (conn && code >= 200 && code < 400) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_len = (*env)->GetMethodID(env, cls_conn, "getContentLength", "()I");
        jmethodID mid_is = (*env)->GetMethodID(env, cls_conn, "getInputStream", "()Ljava/io/InputStream;");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");

        int content_len = (*env)->CallIntMethod(env, conn, mid_len);
        if (tot_kb_out) {
            __atomic_store_n(tot_kb_out, (content_len > 0) ? (content_len >> 10) : 0, __ATOMIC_RELEASE);
        }

        jobject is = (*env)->CallObjectMethod(env, conn, mid_is);
        if ((*env)->ExceptionCheck(env) || !is) {
            (*env)->ExceptionClear(env);
        } else {
            int fd = open(dest_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd >= 0) {
                jclass cls_is = (*env)->FindClass(env, "java/io/InputStream");
                jmethodID mid_read = (*env)->GetMethodID(env, cls_is, "read", "([B)I");
                jmethodID mid_close = (*env)->GetMethodID(env, cls_is, "close", "()V");

                uint8_t cbuf[16384];
                jbyteArray jbuf = (*env)->NewByteArray(env, sizeof(cbuf));
                int64_t total_bytes = 0;
                int ok = 1;

                for (;;) {
                    jint n = (*env)->CallIntMethod(env, is, mid_read, jbuf);
                    if ((*env)->ExceptionCheck(env)) {
                        (*env)->ExceptionClear(env);
                        ok = 0;
                        break;
                    }
                    if (n <= 0) break;
                    (*env)->GetByteArrayRegion(env, jbuf, 0, n, (jbyte*)cbuf);
                    ssize_t w = write(fd, cbuf, (size_t)n);
                    if (w != n) {
                        ok = 0;
                        break;
                    }
                    total_bytes += n;
                    if (dl_kb_out) {
                        __atomic_store_n(dl_kb_out, (int)(total_bytes >> 10), __ATOMIC_RELEASE);
                    }
                    if (pct_out) {
                        int pct = (content_len > 0)
                            ? (int)((total_bytes * 100) / content_len)
                            : (int)((total_bytes >> 14) % 95 + 5);
                        if (pct > 100) pct = 100;
                        __atomic_store_n(pct_out, pct, __ATOMIC_RELEASE);
                    }
                }
                close(fd);
                if (ok && total_bytes > 1024) {
                    if (pct_out) __atomic_store_n(pct_out, 100, __ATOMIC_RELEASE);
                    result = 0;
                }
                (*env)->CallVoidMethod(env, is, mid_close);
                if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
            }
        }
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    } else if (conn) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }

    (*env)->PopLocalFrame(env, NULL);
    jni_detach(attached);
    return result;
}

int jni_install_apk(const char* file_path) {
    if (!g_activity || !file_path) return -1;
    int attached = 0;
    JNIEnv* env = jni_attach(&attached);
    if (!env) return -1;

    if ((*env)->PushLocalFrame(env, 32) < 0) {
        jni_detach(attached);
        return -1;
    }

    int rc = -1;
    /* Reset StrictMode VmPolicy so file:// Uri works without FileProvider Java classes */
    jclass cls_vmb = (*env)->FindClass(env, "android/os/StrictMode$VmPolicy$Builder");
    jclass cls_sm = (*env)->FindClass(env, "android/os/StrictMode");
    if (cls_vmb && cls_sm) {
        jmethodID mid_vmb_init = (*env)->GetMethodID(env, cls_vmb, "<init>", "()V");
        jmethodID mid_vmb_build = (*env)->GetMethodID(env, cls_vmb, "build", "()Landroid/os/StrictMode$VmPolicy;");
        jmethodID mid_setvm = (*env)->GetStaticMethodID(env, cls_sm, "setVmPolicy", "(Landroid/os/StrictMode$VmPolicy;)V");
        jobject b = (*env)->NewObject(env, cls_vmb, mid_vmb_init);
        jobject pol = (*env)->CallObjectMethod(env, b, mid_vmb_build);
        (*env)->CallStaticVoidMethod(env, cls_sm, mid_setvm, pol);
    }
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);

    jclass cls_file = (*env)->FindClass(env, "java/io/File");
    jmethodID mid_f_init = (*env)->GetMethodID(env, cls_file, "<init>", "(Ljava/lang/String;)V");
    jstring jpath = (*env)->NewStringUTF(env, file_path);
    jobject jfile = (*env)->NewObject(env, cls_file, mid_f_init, jpath);

    jclass cls_uri = (*env)->FindClass(env, "android/net/Uri");
    jmethodID mid_fromfile = (*env)->GetStaticMethodID(env, cls_uri, "fromFile", "(Ljava/io/File;)Landroid/net/Uri;");
    jobject juri = (*env)->CallStaticObjectMethod(env, cls_uri, mid_fromfile, jfile);

    jclass cls_intent = (*env)->FindClass(env, "android/content/Intent");
    jmethodID mid_int_init = (*env)->GetMethodID(env, cls_intent, "<init>", "(Ljava/lang/String;)V");
    jmethodID mid_sdt = (*env)->GetMethodID(env, cls_intent, "setDataAndType", "(Landroid/net/Uri;Ljava/lang/String;)Landroid/content/Intent;");
    jmethodID mid_flags = (*env)->GetMethodID(env, cls_intent, "addFlags", "(I)Landroid/content/Intent;");

    jstring jact = (*env)->NewStringUTF(env, "android.intent.action.VIEW");
    jstring jmime = (*env)->NewStringUTF(env, "application/vnd.android.package-archive");
    jobject jintent = (*env)->NewObject(env, cls_intent, mid_int_init, jact);
    (*env)->CallObjectMethod(env, jintent, mid_sdt, juri, jmime);
    /* FLAG_ACTIVITY_NEW_TASK (0x10000000) | FLAG_GRANT_READ_URI_PERMISSION (0x00000001) */
    (*env)->CallObjectMethod(env, jintent, mid_flags, 0x10000001);

    jclass cls_act = (*env)->GetObjectClass(env, g_activity->clazz);
    jmethodID mid_start = (*env)->GetMethodID(env, cls_act, "startActivity", "(Landroid/content/Intent;)V");
    (*env)->CallVoidMethod(env, g_activity->clazz, mid_start, jintent);

    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        rc = -1;
    } else {
        rc = 0;
    }

    (*env)->PopLocalFrame(env, NULL);
    jni_detach(attached);
    return rc;
}

int jni_fetch_icon(const char* url_str, uint32_t* out_rgba_32x32) {
    if (!url_str || !url_str[0] || !out_rgba_32x32) return -1;
    int attached = 0;
    JNIEnv* env = jni_attach(&attached);
    if (!env) return -1;

    if ((*env)->PushLocalFrame(env, 32) < 0) {
        jni_detach(attached);
        return -1;
    }

    int rc = -1;
    int code = 0;
    jobject conn = open_http_conn(env, url_str, &code);
    if (conn && code >= 200 && code < 400) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_is = (*env)->GetMethodID(env, cls_conn, "getInputStream", "()Ljava/io/InputStream;");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");
        jobject is = (*env)->CallObjectMethod(env, conn, mid_is);

        if ((*env)->ExceptionCheck(env) || !is) {
            (*env)->ExceptionClear(env);
        } else {
            jclass cls_bf = (*env)->FindClass(env, "android/graphics/BitmapFactory");
            jmethodID mid_dec = (*env)->GetStaticMethodID(env, cls_bf, "decodeStream", "(Ljava/io/InputStream;)Landroid/graphics/Bitmap;");
            jobject bmp = (*env)->CallStaticObjectMethod(env, cls_bf, mid_dec, is);

            jclass cls_is = (*env)->FindClass(env, "java/io/InputStream");
            jmethodID mid_close = (*env)->GetMethodID(env, cls_is, "close", "()V");
            (*env)->CallVoidMethod(env, is, mid_close);
            if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);

            if (bmp) {
                jclass cls_bmp = (*env)->FindClass(env, "android/graphics/Bitmap");
                jmethodID mid_scale = (*env)->GetStaticMethodID(env, cls_bmp, "createScaledBitmap", "(Landroid/graphics/Bitmap;IIZ)Landroid/graphics/Bitmap;");
                jmethodID mid_pix = (*env)->GetMethodID(env, cls_bmp, "getPixels", "([IIIIIII)V");
                jmethodID mid_rec = (*env)->GetMethodID(env, cls_bmp, "recycle", "()V");

                jobject scaled = (*env)->CallStaticObjectMethod(env, cls_bmp, mid_scale, bmp, 32, 32, JNI_TRUE);
                if (!(*env)->ExceptionCheck(env) && scaled) {
                    jintArray jpix = (*env)->NewIntArray(env, 1024);
                    (*env)->CallVoidMethod(env, scaled, mid_pix, jpix, 0, 32, 0, 0, 32, 32);
                    if (!(*env)->ExceptionCheck(env)) {
                        jint tmp[1024];
                        (*env)->GetIntArrayRegion(env, jpix, 0, 1024, tmp);
                        for (int i = 0; i < 1024; i++) {
                            uint32_t c = (uint32_t)tmp[i];
                            out_rgba_32x32[i] = (c & 0xFF00FF00u) | ((c & 0xFFu) << 16) | ((c >> 16) & 0xFFu);
                        }
                        rc = 0;
                    } else {
                        (*env)->ExceptionClear(env);
                    }
                    if (scaled != bmp) {
                        (*env)->CallVoidMethod(env, scaled, mid_rec);
                    }
                } else {
                    (*env)->ExceptionClear(env);
                }
                (*env)->CallVoidMethod(env, bmp, mid_rec);
                if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
            } else {
                if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
            }
        }
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    } else if (conn) {
        jclass cls_conn = (*env)->FindClass(env, "java/net/HttpURLConnection");
        jmethodID mid_disc = (*env)->GetMethodID(env, cls_conn, "disconnect", "()V");
        (*env)->CallVoidMethod(env, conn, mid_disc);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }

    (*env)->PopLocalFrame(env, NULL);
    jni_detach(attached);
    return rc;
}
