import type {
  ActivateTabResponse,
  ConnectionState,
  PopupStatusResponse,
  TabCaptureState,
} from "./protocol";

const connectionPillEl = document.getElementById("connection-pill") as HTMLSpanElement;
const endpointTextEl = document.getElementById("endpoint-text") as HTMLSpanElement;
const capturedCountEl = document.getElementById("captured-count") as HTMLElement;
const audibleCountEl = document.getElementById("audible-count") as HTMLElement;
const tabStatePillEl = document.getElementById("tab-state-pill") as HTMLSpanElement;
const tabTitleEl = document.getElementById("tab-title") as HTMLDivElement;
const tabMetricsEl = document.getElementById("tab-metrics") as HTMLDivElement;
const tabErrorEl = document.getElementById("tab-error") as HTMLDivElement;
const activateBtnEl = document.getElementById("activate-btn") as HTMLButtonElement;
const hintTextEl = document.getElementById("hint-text") as HTMLParagraphElement;

let activeTabId: number | null = null;
let autoActivationAttempted = false;

function setPill(el: HTMLSpanElement, label: string, tone: "ok" | "warn" | "err" | "idle"): void {
  el.textContent = label;
  el.className = `pill ${tone}`;
}

function renderConnection(state: ConnectionState, serverName: string | null): void {
  switch (state) {
    case "connected":
      setPill(connectionPillEl, serverName ? `Conectado · ${serverName}` : "Conectado", "ok");
      break;
    case "connecting":
      setPill(connectionPillEl, "Conectando…", "warn");
      break;
    case "disconnected":
      setPill(connectionPillEl, "Desconectado", "err");
      break;
  }
}

function renderTabCaptureState(state: TabCaptureState): void {
  switch (state) {
    case "active":
      setPill(tabStatePillEl, "Boost activo", "ok");
      break;
    case "needsActivation":
      setPill(tabStatePillEl, "Requiere 1 clic", "warn");
      break;
    case "error":
      setPill(tabStatePillEl, "Error", "err");
      break;
    case "idle":
      setPill(tabStatePillEl, "Control 0-100% listo", "idle");
      break;
  }
}

function activateTab(tabId: number): void {
  autoActivationAttempted = true;
  activateBtnEl.disabled = true;
  void chrome.runtime
    .sendMessage({
      target: "background",
      action: "ACTIVATE_TAB",
      tabId,
    })
    .then((response: ActivateTabResponse) => {
      if (response?.status) {
        renderStatus(response.status);
      } else {
        return refreshStatus();
      }
    })
    .catch(() => {
      activateBtnEl.disabled = true;
void refreshStatus().catch(() => {
  setPill(tabStatePillEl, "Error", "err");
  tabTitleEl.textContent = "No se pudo consultar el estado";
  tabMetricsEl.textContent = "Recarga la extensión e intenta nuevamente.";
});
    });
}

function renderStatus(status: PopupStatusResponse): void {
  renderConnection(status.connectionState, status.serverName);
  endpointTextEl.textContent = status.endpoint;
  capturedCountEl.textContent = String(status.capturedCount);
  audibleCountEl.textContent = String(status.audibleCount);

  const tab = status.activeTab;
  if (!tab) {
    setPill(tabStatePillEl, "Sin pestaña", "idle");
    tabTitleEl.textContent = "No hay pestaña activa";
    tabMetricsEl.textContent = "Abre una pestaña web con audio para controlarla.";
    tabErrorEl.classList.add("hidden");
    activateBtnEl.disabled = true;
    return;
  }

  activeTabId = tab.tabId;
  renderTabCaptureState(tab.captureState);
  tabTitleEl.textContent = tab.title;

  const percent = Math.round(tab.gain * 100);
  const muteSuffix = tab.muted ? " · Silenciada" : "";
  const audioPrefix = tab.audible ? "Reproduciendo audio" : "Sin audio activo";
  tabMetricsEl.textContent = `${audioPrefix} · Volumen: ${percent}%${muteSuffix}`;

  if (tab.errorMessage) {
    tabErrorEl.textContent = tab.errorMessage;
    tabErrorEl.classList.remove("hidden");
  } else {
    tabErrorEl.textContent = "";
    tabErrorEl.classList.add("hidden");
  }

  if (!tab.capturable) {
    activateBtnEl.disabled = true;
    hintTextEl.textContent = "Chrome no permite capturar páginas internas del navegador.";
  } else if (tab.captureState === "active") {
    activateBtnEl.disabled = true;
    hintTextEl.textContent = "Boost hasta 200% activo en esta pestaña.";
  } else {
    activateBtnEl.disabled = false;
    hintTextEl.textContent =
      "0–100% y Play/Pause funcionan sin activar nada. Pulsa solo si quieres Boost >100%.";

    // 1-click UX: opening the extension icon while a tab awaits activation activates Boost immediately.
    if (
      !autoActivationAttempted &&
      (tab.captureState === "needsActivation" || (tab.captureState === "idle" && tab.gain > 1.0005))
    ) {
      autoActivationAttempted = true;
      activateTab(tab.tabId);
    }
  }
}

async function queryActiveTabId(): Promise<number | null> {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  return typeof tab?.id === "number" ? tab.id : null;
}

async function refreshStatus(): Promise<void> {
  activeTabId = await queryActiveTabId();
  const status = (await chrome.runtime.sendMessage({
    target: "background",
    action: "GET_STATUS",
    tabId: activeTabId,
  })) as PopupStatusResponse;

  if (status) {
    renderStatus(status);
  }
}

activateBtnEl.addEventListener("click", () => {
  if (activeTabId === null) {
    return;
  }
  activateTab(activeTabId);
});

activateBtnEl.disabled = true;
void refreshStatus().catch(() => {
  setPill(tabStatePillEl, "Error", "err");
  tabTitleEl.textContent = "No se pudo consultar el estado";
  tabMetricsEl.textContent = "Recarga la extensión e intenta nuevamente.";
});
