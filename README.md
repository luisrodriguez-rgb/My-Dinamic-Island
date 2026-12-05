# My-Sound

Mezclador nativo para **macOS (14.2+)** incluye **Isla Dinámica Liquid Glass integrada en el notch** y barra de menú (`LSUIElement = true`) que controla el volumen y amplificación (hasta **200%**) **por aplicación** usando Core Audio Process Taps, **por pestaña en Safari** de forma nativa (JXA + Web Audio) y **por pestaña de navegador Chromium** mediante extensión Manifest V3 + Web Audio API, con controles **Play / Pause / ±10s** por pestaña y salto directo a pestaña.

---

## Arquitectura

My-Sound está dividido en módulos desacoplados comunicados por protocolos Swift y un contrato WebSocket JSON local documentado en [protocol.md](protocol.md):

```text
┌──────────────────────────────┐        WebSocket (ws://127.0.0.1:48921)       ┌─────────────────────────────────┐
│  MySoundApp (Menu Bar UI)    │ <───────────────────────────────────────────> │  Chromium Extension (MV3)       │
│  Swift 6 + SwiftUI + AppKit  │    Origin: chrome-extension://<id>            │  TypeScript + tabCapture        │
└──────────────┬───────────────┘                                               │  Offscreen AudioContext+GainNode│
               │                                                               └─────────────────────────────────┘
    ┌──────────┴──────────┐
    ▼                     ▼
┌────────────────┐  ┌──────────────────────────┐
│ AudioEngine    │  │ Bridge                   │
│ CoreAudio Taps │  │ Network.framework        │
│ + CAtomicAudio │  │ NWListener + WS Server   │
└────────────────┘  └──────────────────────────┘
```

| Módulo | Ruta | Responsabilidad |
| --- | --- | --- |
| **CAtomicAudio** | `Sources/CAtomicAudio/` | DSP C11 estrictamente *real-time safe* (`_Atomic` lock-free, rampa lineal sin clics, mapeo *interleaved ↔ planar*, offset de entrada para dispositivos combo, soft-clipping `tanh` por encima de `0.85` en zona boost, telemetría de silencio). |
| **MySoundCore** | `Sources/MySoundCore/` | Modelos `Sendable` (`AudioApp`, `BrowserTab`, `GainLimits`), codificación JSON del protocolo (`ClientMessage`, `ServerMessage`) y contratos `AudioControllerProtocol` / `BridgeServiceProtocol`. |
| **AudioEngine** | `Sources/AudioEngine/` | `ProcessMonitor` (`kAudioHardwarePropertyProcessObjectList`, resolución del proceso responsable para helpers XPC WebKit vía `responsibility_get_pid_responsible_for_pid`, agrupación por app padre y reinicio tras `kAudioHardwarePropertyServiceRestarted`), `AppTapSession` (`CATapDescription` + Aggregate Device privado + validación Float32 PCM + teardown ordenado) y `CoreAudioController`. |
| **Bridge** | `Sources/Bridge/` | `WebSocketBridgeServer` en `127.0.0.1:48921` con defensa CSWSH (`Origin`), `SafariTabBridge` nativo por pestañas vía JXA (`osascript -l JavaScript` sin extensión externa, detección de permisos de Automatización/JS y Boost Web Audio seguro cuando `AudioContext` está desbloqueado), `CompositeBridgeService` unificador y `StreamBroadcaster` libre de deadlocks. |
| **UI & MySoundApp** | `Sources/UI/`, `Sources/MySoundApp/` | **Isla Dinámica Liquid Glass** (`LiquidGlassStyle`, `NotchIslandController`, `NotchIslandView`) con desenfoque nativo `NSVisualEffectView`, animación *spring* en dos fases, cursores `pointingHand` en controles interactivos, atajo global **`⌃⌥M`** vía Carbon (`GlobalHotKeyManager`, sin permisos de Accesibilidad), menú contextual con clic derecho en barra de menú, controles multimedia inline por pestaña, tira **Now Playing** multi-pestaña, subtítulos por dominio y `SafeFaviconImage` anti-SSRF. |
| **Extensión MV3** | `browser-extension/` | Service Worker (`background.ts`), content script multi-frame (`content.ts` para control `0%–100%` en 0 clics incluso en flujos WebRTC como Meet y detección inteligente `isControllableMediaDescriptor`), documento Offscreen (`offscreen.ts` con `AudioContext` + `GainNode` + `WaveShaperNode` y rasterización PNG de favicons) y popup de activación (`popup.html`). |

---

## Requisitos

- **macOS 14.2 o superior** (API `AudioHardwareCreateProcessTap` / `CATapDescription`).
- **Swift 6+** (Xcode Command Line Tools o Xcode; la compilación principal usa **Swift Package Manager**, y se incluye `project.yml` para **XcodeGen**).
- **Node.js 20+** y **pnpm** (para compilar y probar la extensión Chromium).
- **Navegador Chromium** (Chrome, Arc, Brave, Edge, Vivaldi) para el control por pestaña.

---

## Compilar y Ejecutar

### 1. App macOS (`build/MySound.app`)

> **Importante:** No ejecutes la app directamente con `swift run MySoundApp` si quieres probar el audio por aplicación: un binario suelto sin `.app` no tiene `Info.plist` incrustado y macOS denegará `NSAudioCaptureUsageDescription`. Usa siempre el bundle `.app`.

```bash
./scripts/bundle-app.sh --install
open /Applications/MySound.app
```

El script genera/empaqueta el ícono nativo **Liquid Glass** (`Resources/AppIcon.icns` vía `scripts/generate-icon.swift`), firma la app e instala `MySound.app` en `/Applications` (o `~/Applications` si no hay permisos) para que aparezca en **Spotlight** y **Aplicaciones**.

Al abrir `/Applications/MySound.app`, la app se ubica en la barra de menú **y** ancla la **Isla Dinámica** exactamente al tamaño físico del *notch* de tu MacBook (o como píldora Liquid Glass centrada en pantallas sin notch), disponible en **todos tus Escritorios / Spaces** y apps en pantalla completa:
- **En silencio / reposo**: ocupa exactamente el ancho físico del notch (`0 px` adicionales) para no estorbar la barra de menú, con un sutil brillo *glass* en el borde inferior al pasar el cursor.
- **Con audio activo**: despliega con animación *spring* dos alas compactas en vidrio translúcido (ícono de app/pestaña a la izquierda + ecualizador degradado cian/menta a la derecha).
- Pasa el cursor, haz clic en el notch o pulsa **`⌃⌥M`** (`Control + Option + M`) para abrirla con efecto elástico; al interactuar tras hover queda fijada hasta pulsar `Esc`, **`⌃⌥M`**, el botón cerrar o hacer clic fuera.
- **Cómo cerrar My-Sound rápidamente**: por diseño `LSUIElement = true` las utilidades de barra de menú no aparecen en «Forzar salida» (`⌘⌥Esc`); puedes cerrarla en un instante con **clic derecho en el ícono de My-Sound en la barra de menú → Salir de My-Sound**, con **`⌘Q`**, o con el botón **Salir** en el pie de la Isla.

#### Mantener permisos TCC entre recompilaciones
Por defecto `scripts/bundle-app.sh` firma con firma *ad-hoc* (`-`), cuyo CDHash cambia en cada compilación (macOS puede pedir permiso de captura de audio nuevamente al recompilar). Si tienes un certificado local autofirmado en tu Llavero (*Acceso a Llaveros* → Certificado autofirmado de firma de código) o de Apple Developer, pásalo en `CODESIGN_IDENTITY`:

```bash
CODESIGN_IDENTITY="My-Sound Local Dev" ./scripts/bundle-app.sh
```

Para generar un proyecto `.xcodeproj` opcional si tienes Xcode + XcodeGen instalados:

```bash
xcodegen generate
```

### 2. Extensión de Navegador (`browser-extension/dist/`)

```bash
pnpm --dir browser-extension install
pnpm --dir browser-extension run build
```

Luego cárgala (o recárgala tras recompilar) en Chrome / Arc / Brave / Edge:
1. Abre `chrome://extensions`.
2. Activa **Modo de desarrollador** (esquina superior derecha).
3. Haz clic en **Cargar descomprimida** (*Load unpacked*) y selecciona `browser-extension/dist/` (si ya estaba cargada, pulsa el botón **Actualizar / Reload ↻** en la tarjeta de My-Sound).

### 3. Control Individual por Pestaña en Safari (Sin extensión)

Safari permite controlar volumen (`0%–200%`), silenciar, pausar/reanudar, adelantar/retroceder `±10s` y enfocar cada pestaña por separado de manera nativa desde `SafariTabBridge`:
1. En **Safari → Ajustes → Avanzado**, activa **Mostrar funciones para desarrolladores web**.
2. En la barra de menú de Safari, abre **Desarrollo → Permitir JavaScript desde Eventos Apple**.
3. Cuando macOS pregunte **«My-Sound quiere controlar Safari»**, pulsa **Permitir** (o habilítalo en **Ajustes del Sistema → Privacidad y Seguridad → Automatización**).
4. Para amplificar una pestaña de Safari por encima de `100%` (Boost `101%–200%`), Safari exige que la pestaña haya tenido al menos una interacción (`AudioContext` desbloqueado); si aparece el aviso *«Boost >100%: clic en pestaña»*, haz un clic breve dentro de esa pestaña y el volumen subirá automáticamente sin cortar el audio mientras tanto.

---

## Uso y Controles

- **Isla Dinámica Liquid Glass en el Notch + Barra de Menú**:
  - **Atajo global `⌃⌥M` (`Control + Option + M`)**: despliega o cierra la Isla Dinámica desde cualquier aplicación o escritorio virtual sin pedir permisos de Accesibilidad y sin chocar con atajos estándar de macOS ni tildes del teclado en español.
  - **Controles por pestaña + Tira «Now Playing»**: en cualquier pestaña con reproductor real (YouTube, Spotify Web, Vimeo, cursos, etc.) puedes **pausar/reanudar**, **retroceder/adelantar `±10s`** (cuando la duración ≥ 15 s) y ver progreso directamente en cada tarjeta o en la tira superior (con selector `< 1/N >` si tienes varios reproductores). En llamadas WebRTC (Google Meet) o notificaciones cortas (`< 5 s`), se ocultan los botones falsos de pausa/adelanto pero el control de volumen `0%–100%` en 0 clics y el botón Mute siguen funcionando normalmente.
  - **Diseño Apple Liquid Glass y micro-animaciones**: superficie translúcida con desenfoque detrás de la ventana, reflejo especular en bordes, tarjetas reactivas al pasar el cursor y puntero interactivo (`pointingHand`) sobre botones, íconos y sliders.
- **Control en 0 clics vs Boost (>100%) en navegador**:
  - **`0%` – `100%` (0 clics)**: atenúa y silencia al instante mediante el content script (`content.ts`) en pestañas e iframes (YouTube, Meet, etc.) sin tocar el ícono de la extensión.
  - **`101%` – `200%` (Boost — 1 clic la primera vez)**: Chrome exige activar `tabCapture` una vez desde el ícono de My-Sound en la barra del navegador cuando subes por encima de `100%`.
- **Subtítulos e íconos limpios (Safari, Meet y apps)**:
  - Las pestañas muestran su dominio limpio (`youtube.com`, `meet.google.com`) e íconos rasterizados en PNG sin badges repetitivos.
  - En **Safari**, cada pestaña multimedia aparece por separado en la sección **Pestañas del Navegador**, mientras los procesos auxiliares `com.apple.WebKit.*` resuelven su PID responsable real en la sección de aplicaciones sin afectar a Mail o Notas.
- **Sliders (`0%` – `200%`)**:
  - `0%` – `100%` (azul): atenuación lineal con paso directo transparente en `100%` (y *detent* magnético entre `97%` y `103%`).
  - `101%` – `200%` (naranja): zona *boost* con soft-clipper `tanh` suave a partir de `0.85` para evitar saturación digital áspera.
  - **Doble clic** sobre el slider: restablece el canal a `100%`.
  - **Scroll de trackpad / rueda**: ajusta el volumen directamente sobre cualquier slider respetando la dirección de scroll natural de macOS.
- **Atajos locales** (con la Isla o popover enfocados):
  - `Esc`: cerrar la Isla Dinámica.
  - `⌘M`: silenciar / reactivar todos los canales.
  - `⌘R`: refrescar lista de aplicaciones y sincronizar pestañas.
  - `⌘0`: restablecer todas las apps y pestañas al `100%`.
  - `⌘Q`: salir de la app liberando todos los Process Taps y Aggregate Devices.

---

## Seguridad y Garantías de Audio en Tiempo Real

- **Callback RT estricto (`AppTapSession` + `CAtomicAudio`)**: el bloque `AudioDeviceCreateIOProcIDWithBlock` captura únicamente un `OpaquePointer` nativo; no realiza allocations, locks, logs ni llamadas Swift Concurrency (`Task`/`await`).
- **Orden estricto de cierre**: `AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice` → `AudioHardwareDestroyProcessTap` → `mysound_gain_state_destroy` en una cola serial dedicada (`com.mysound.audio.lifecycle`).
- **Protección contra Cross-Site WebSocket Hijacking (CSWSH)**: el servidor WebSocket escucha exclusivamente en `127.0.0.1:48921`, exige cabecera `Origin: chrome-extension://<id>`, requiere handshake `hello` (`version == 1`) antes de procesar pestañas y aplica límites de 256 KB por mensaje, 16 conexiones concurrentes, 200 pestañas por cliente y timeouts de handshake (10 s) / inactividad (65 s).
- **Defensa SSRF en favicons (`SafeFaviconImage` y `offscreen.ts`)**: `isPublicHttpsUrl` y `SafeFaviconValidator` aceptan únicamente `https://` públicos (validando direcciones/CIDRs IPv4 e IPv6 completas, rechazando hosts numéricos/hex/octal no canónicos y resolución DNS `getaddrinfo` privada) y `data:image/*` raster ≤ 64 KB; desactivan redirecciones HTTP (`redirect: "error"` en extensión y `willPerformHTTPRedirection` → `nil` en Swift), leen respuestas en streaming con límite de 256 KB y desactivan cookies/caché persistente.
- **Aislamiento de mensajes MV3**: `background.ts` y `offscreen.ts` validan `sender.id === chrome.runtime.id` antes de procesar mensajes internos.
- **Atajo global seguro sin Accesibilidad**: `GlobalHotKeyManager` usa `RegisterEventHotKey` de Carbon con `WeakCallbackBox` retenida/liberada en `@MainActor` para evitar permisos invasivos de Accesibilidad o punteros colgantes al desmontar la app.

---

## Pruebas Automatizadas

### Suite Swift (`MySoundCoreTests`, `AudioEngineTests`, `BridgeTests`, `UITests`)

Con **Xcode** instalado:
```bash
swift test
```

Con **Command Line Tools** únicamente (sin `Xcode.app`, pasando rutas de `Testing.framework` y `lib_TestingInterop.dylib`):
```bash
swift build -Xswiftc -warnings-as-errors
swift test \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

### Suite de la Extensión Chromium

```bash
pnpm --dir browser-extension run typecheck
pnpm --dir browser-extension test
```

---

## Solución de Problemas

### 1. Muevo el slider de una app y aparece el aviso de permiso / silencio total
macOS no muestra un error al crear el Process Tap si negaste el permiso de grabación de audio del sistema; en su lugar entrega buffers en ceros.
- Pulsa **«Abrir Ajustes»** en el banner (o **«Permisos»** en el pie del popover) y activa **My-Sound** en **Privacidad y Seguridad → Grabación de audio del sistema (o Grabación de pantalla y audio del sistema)**.
- Si recompilaste con firma *ad-hoc*, restablece el permiso previo y reinicia la app:
  ```bash
  tccutil reset AudioCapture com.mysound.app
  ```

### 2. Una pestaña pide «Activar Boost >100%» al subir de 100%
Entre **0% y 100%**, el control funciona al instante en **0 clics** gracias al content script en la página. Solo al cruzar por encima de **100%** (zona Boost), Manifest V3 exige un gesto explícito para habilitar `chrome.tabCapture.getMediaStreamId`:
- Haz clic en el ícono de **My-Sound** en la barra de herramientas del navegador y pulsa **«Activar control en esta pestaña»** (el popup deshabilita el botón brevemente mientras carga el estado y muestra errores claros si la pestaña no es capturable, como `chrome://`).
- El botón **Mute** y el rango `0%–100%` funcionan igualmente sin activar `tabCapture`.

### 3. Dispositivos Bluetooth / USB con micrófono integrado (AirPods, interfaces USB)
En dispositivos combo, Core Audio expone los canales de entrada del micrófono al principio del `AudioBufferList` de entrada del Aggregate Device. `AppTapSession` consulta `kAudioDevicePropertyStreamConfiguration` en `kAudioDevicePropertyScopeInput` para calcular `tap_input_buffer_offset` y leer únicamente los buffers del Process Tap, validando además que el formato de entrada/salida sea PCM Float32 de 32 bits.
