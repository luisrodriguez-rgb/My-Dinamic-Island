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
      setPill(tabStatePillEl, "Activa", "ok");
      break;
    case "needsActivation":
      setPill(tabStatePillEl, "Requiere activación", "warn");
      break;
    case "error":
      setPill(tabStatePillEl, "Error", "err");
      break;
    case "idle":
      setPill(tabStatePillEl, "Inactiva", "idle");
      break;
  }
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
    hintTextEl.textContent = "El control de volumen y boost (hasta 200%) está activo en esta pestaña.";
  } else {
    activateBtnEl.disabled = false;
    hintTextEl.textContent =
      "Pulsa el botón para autorizar el control de ganancia en esta pestaña.";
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
  const targetTabId = activeTabId;
  activateBtnEl.disabled = true;

  void chrome.runtime
    .sendMessage({
      target: "background",
      action: "ACTIVATE_TAB",
      tabId: targetTabId,
    })
    .then((response: ActivateTabResponse) => {
      if (response?.status) {
        renderStatus(response.status);
      } else {
        return refreshStatus();
      }
    })
    .catch(() => {
      void refreshStatus();
    });
});

void refreshStatus();
