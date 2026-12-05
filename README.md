# NanoAPK Finder (`arm64-v8a`)

Buscador y descargador de APKs ultra-ligero para Android (`arm64-v8a`), construido con **Android NDK `NativeActivity`**, **ensamblador ARM64 (`src/main.s`)**, interfaz **100% procedural** sobre `ANativeWindow_Buffer` y cero assets externos (sin XML de layouts, sin PNG/SVG, sin fuentes `.ttf`, sin `classes.dex`).

## Características Técnicas

- **Núcleo en Ensamblador ARM64 (`src/main.s`)**:
  - Loop de eventos (`ALooper`), manejo táctil/teclado (`AInputQueue`), llamadas al sistema Linux (`mmap`, `munmap`, `read` vía `svc #0`), buscador de patrones HTML/JSON en memoria y motor gráfico demoscene.
- **Interfaz 100% Procedural**:
  - Renderizado directo a framebuffer (`ANativeWindow_Buffer` en formato `RGBA_8888`).
  - Paleta dinámica por operaciones bit a bit, barra de progreso animada e ícono de descarga dibujado matemáticamente píxel a píxel.
  - Fuente tipográfica bitmap monocromática 8×8 empaquetada en `760` bytes (`ASCII 0x20..0x7E`).
- **Enlace Mínimo NDK/JNI (`src/glue.c`)**:
  - Invocación del teclado nativo de Android (`ANativeActivity_showSoftInput`).
  - Peticiones HTTPS ligeras reutilizando `HttpURLConnection` del sistema (sin incluir OpenSSL estático).
  - Lanzamiento del instalador nativo (`ACTION_VIEW` con MIME `application/vnd.android.package-archive`).
- **Fuentes soportadas**: Aptoide, F-Droid, Uptodown y APKMirror.

## Cómo descargar el APK desde GitHub Actions

1. Ve a la pestaña **Actions** en este repositorio de GitHub.
2. Selecciona la ejecución más reciente del workflow **Build NanoAPK (ARM64 Assembly)**.
3. En la sección **Artifacts** (al final de la página del run), descarga **`nano-apk-finder-arm64`**.
4. Descomprime el `.zip` descargado para obtener `nano-apk-finder.apk` e instálalo en tu dispositivo Android `arm64-v8a` (habilitando la instalación desde orígenes desconocidos si Android lo solicita).

## Compilación Local

Requiere Android SDK (`aapt2`, `zipalign`, `apksigner`) y Android NDK (`aarch64-linux-android24-clang`):

```bash
export ANDROID_HOME=/ruta/al/android-sdk
export ANDROID_NDK_LATEST_HOME=/ruta/al/android-ndk
./build.sh
```

El binario firmado se genera en `build/nano-apk-finder.apk`.
