# My-Sound

Mezclador nativo de barra de menú para **macOS (14.2+)** que controla el volumen y amplificación (hasta **200%**) **por aplicación** usando Core Audio Process Taps y **por pestaña de navegador Chromium** mediante una extensión Manifest V3 + Web Audio API.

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
| **AudioEngine** | `Sources/AudioEngine/` | `ProcessMonitor` (`kAudioHardwarePropertyProcessObjectList`, agrupación de helpers por proceso padre, reinicio tras `kAudioHardwarePropertyServiceRestarted`), `AppTapSession` (`CATapDescription` + Aggregate Device privado + validación Float32 PCM + teardown ordenado) y `CoreAudioController` (taps bajo demanda, debounce de 1.5 s al volver a 100%, detección de permiso denegado). |
| **Bridge** | `Sources/Bridge/` | `WebSocketBridgeServer` en `127.0.0.1:48921` con defensa CSWSH (`Origin`), límites de conexiones/mensajes/pestañas, expiración de handshakes incompletos y `StreamBroadcaster` libre de deadlocks. |
| **UI & MySoundApp** | `Sources/UI/`, `Sources/MySoundApp/` | `MenuBarExtra` (`LSUIElement = true`), `MixerViewModel` (`@Observable`), sliders `0%–200%` con detent en 100% y soporte de scroll de trackpad, `SafeFaviconImage` anti-SSRF y limpieza síncrona ante `applicationWillTerminate`, `SIGINT` y `SIGTERM`. |
| **Extensión MV3** | `browser-extension/` | Service Worker (`background.ts`), documento Offscreen (`offscreen.ts` con `AudioContext` + `GainNode` + `WaveShaperNode` continuo) y popup de activación (`popup.html`). |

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
./scripts/bundle-app.sh
open build/MySound.app
```

Al abrir `build/MySound.app` (o volver a ejecutar `open build/MySound.app`), el panel del mezclador se abre automáticamente en pantalla. Si el ícono de la barra de menú queda oculto tras el *notch* de un MacBook o un gestor de barra de menú, abre un panel flotante en la esquina superior derecha.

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

Luego cárgala en Chrome / Arc / Brave / Edge:
1. Abre `chrome://extensions`.
2. Activa **Modo de desarrollador** (esquina superior derecha).
3. Haz clic en **Cargar descomprimida** (*Load unpacked*) y selecciona la carpeta `browser-extension/dist/`.

---

## Uso y Controles

- **Sliders (`0%` – `200%`)**:
  - `0%` – `100%` (azul): atenuación lineal con paso directo transparente en `100%` (y *detent* magnético entre `97%` y `103%`).
  - `101%` – `200%` (naranja): zona *boost* con soft-clipper `tanh` suave a partir de `0.85` para evitar saturación digital áspera.
  - **Doble clic** sobre el slider: restablece el canal a `100%`.
  - **Scroll de trackpad / rueda**: ajusta el volumen directamente sobre cualquier slider respetando la dirección de scroll natural de macOS.
- **Atajos de teclado** (con el popover abierto):
  - `⌘M`: silenciar / reactivar todos los canales.
  - `⌘R`: refrescar lista de aplicaciones y sincronizar pestañas.
  - `⌘0`: restablecer todas las apps y pestañas al `100%`.
  - `⌘Q`: salir de la app liberando todos los Process Taps y Aggregate Devices.

---

## Seguridad y Garantías de Audio en Tiempo Real

- **Callback RT estricto (`AppTapSession` + `CAtomicAudio`)**: el bloque `AudioDeviceCreateIOProcIDWithBlock` captura únicamente un `OpaquePointer` nativo; no realiza allocations, locks, logs ni llamadas Swift Concurrency (`Task`/`await`).
- **Orden estricto de cierre**: `AudioDeviceStop` → `AudioDeviceDestroyIOProcID` → `AudioHardwareDestroyAggregateDevice` → `AudioHardwareDestroyProcessTap` → `mysound_gain_state_destroy` en una cola serial dedicada (`com.mysound.audio.lifecycle`).
- **Protección contra Cross-Site WebSocket Hijacking (CSWSH)**: el servidor WebSocket escucha exclusivamente en `127.0.0.1:48921`, exige cabecera `Origin: chrome-extension://<id>`, requiere handshake `hello` (`version == 1`) antes de procesar pestañas y aplica límites de 256 KB por mensaje, 16 conexiones concurrentes, 200 pestañas por cliente y timeouts de handshake (10 s) / inactividad (65 s).
- **Defensa SSRF en favicons (`SafeFaviconImage`)**: acepta únicamente `https://` públicos (validando direcciones con `inet_pton`, `inet_aton` y resolución DNS `getaddrinfo` previa) y `data:image/*` raster ≤ 64 KB; desactiva redirecciones HTTP (`willPerformHTTPRedirection` → `nil`), cookies y caché persistente.
- **Aislamiento de mensajes MV3**: `background.ts` y `offscreen.ts` validan `sender.id === chrome.runtime.id` antes de procesar mensajes internos.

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

### 2. Una pestaña muestra «Activar en extensión» (badge `!`)
Por restricciones de seguridad de Manifest V3, Chrome exige un gesto explícito del usuario en la extensión antes de permitir `chrome.tabCapture.getMediaStreamId` sobre una pestaña que no ha interactuado con la extensión:
- Haz clic en el ícono de **My-Sound** en la barra de herramientas del navegador y pulsa **«Activar control en esta pestaña»**.
- (El botón **Mute** en la app de macOS funciona igualmente de forma inmediata usando el silencio nativo de Chrome incluso antes de activar `tabCapture`.)

### 3. Dispositivos Bluetooth / USB con micrófono integrado (AirPods, interfaces USB)
En dispositivos combo, Core Audio expone los canales de entrada del micrófono al principio del `AudioBufferList` de entrada del Aggregate Device. `AppTapSession` consulta `kAudioDevicePropertyStreamConfiguration` en `kAudioDevicePropertyScopeInput` para calcular `tap_input_buffer_offset` y leer únicamente los buffers del Process Tap, validando además que el formato de entrada/salida sea PCM Float32 de 32 bits.
