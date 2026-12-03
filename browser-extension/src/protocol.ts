export const PROTOCOL_VERSION = 1 as const;
export const GAIN_MIN = 0.0;
export const GAIN_UNITY = 1.0;
export const GAIN_MAX = 2.0;
export const SEEK_MAX_ABS_SEC = 300;
export const WS_ENDPOINT = "ws://127.0.0.1:48921";

export type TabCaptureState = "idle" | "active" | "needsActivation" | "error";

export interface WireTab {
  tabId: number;
  windowId: number | null;
  title: string;
  url: string | null;
  favIconUrl: string | null;
  audible: boolean;
  gain: number;
  muted: boolean;
  captureState: TabCaptureState;
  errorMessage: string | null;
  isPlaying?: boolean | null;
  hasMedia?: boolean | null;
  currentTime?: number | null;
  duration?: number | null;
  mediaTitle?: string | null;
  mediaArtist?: string | null;
  artworkUrl?: string | null;
}

export type ClientMessage =
  | {
      type: "hello";
      version: number;
      clientId: string;
      browserName: string;
    }
  | {
      type: "tabsUpdate";
      clientId: string;
      tabs: WireTab[];
    }
  | {
      type: "tabState";
      clientId: string;
      tabId: number;
      gain: number;
      muted: boolean;
      captureState: TabCaptureState;
      errorMessage: string | null;
    }
  | {
      type: "pong";
      timestamp: number;
    };

export type ServerMessage =
  | {
      type: "welcome";
      version: number;
      serverName: string;
    }
  | {
      action: "setVolume";
      tabId: number;
      gain: number;
    }
  | {
      action: "setMute";
      tabId: number;
      muted: boolean;
    }
  | {
      action: "resetTab";
      tabId: number;
    }
  | {
      action: "togglePlayPause";
      tabId: number;
    }
  | {
      action: "seekBy";
      tabId: number;
      deltaSeconds: number;
    }
  | {
      action: "focusTab";
      tabId: number;
    }
  | {
      action: "requestSync";
    }
  | {
      action: "ping";
      timestamp: number;
    };

export type ConnectionState = "disconnected" | "connecting" | "connected";

export interface PopupTabStatus {
  tabId: number;
  title: string;
  url: string | null;
  audible: boolean;
  gain: number;
  muted: boolean;
  captureState: TabCaptureState;
  errorMessage: string | null;
  capturable: boolean;
}

export interface PopupStatusResponse {
  connectionState: ConnectionState;
  endpoint: string;
  serverName: string | null;
  capturedCount: number;
  audibleCount: number;
  activeTab: PopupTabStatus | null;
}

export interface ContentMediaSnapshot {
  hasMedia: boolean;
  isPlaying: boolean;
  currentTime: number | null;
  duration: number | null;
  mediaTitle: string | null;
  mediaArtist: string | null;
  artworkUrl: string | null;
}

export type ContentRequest =
  | {
      target: "content";
      action: "CONTENT_SET_VOLUME";
      gain: number;
      muted: boolean;
    }
  | {
      target: "content";
      action: "CONTENT_TOGGLE_PLAY_PAUSE";
    }
  | {
      target: "content";
      action: "CONTENT_SEEK_BY";
      deltaSeconds: number;
    }
  | {
      target: "content";
      action: "CONTENT_QUERY_MEDIA";
    };

export type ContentResponse =
  | {
      ok: true;
      media: ContentMediaSnapshot;
      hasVolumeTarget?: boolean;
    }
  | {
      ok: false;
      error: string;
    };

export type OffscreenRequest =
  | {
      target: "offscreen";
      action: "CAPTURE_AND_SET_GAIN";
      tabId: number;
      streamId: string;
      gain: number;
    }
  | {
      target: "offscreen";
      action: "SET_GAIN";
      tabId: number;
      gain: number;
    }
  | {
      target: "offscreen";
      action: "RELEASE_TAB";
      tabId: number;
    }
  | {
      target: "offscreen";
      action: "GET_CAPTURED_TABS";
    }
  | {
      target: "offscreen";
      action: "RENDER_FAVICON_DATA_URL";
      url: string;
    };

export type OffscreenResponse =
  | {
      ok: true;
      capturedTabIds?: number[];
      dataUrl?: string | null;
    }
  | {
      ok: false;
      error: string;
    };

export type BackgroundRequest =
  | {
      target: "background";
      action: "GET_STATUS";
      tabId: number | null;
    }
  | {
      target: "background";
      action: "ACTIVATE_TAB";
      tabId: number;
    }
  | {
      target: "background";
      action: "OFFSCREEN_TAB_ENDED";
      tabId: number;
    }
  | {
      target: "background";
      action: "CONTENT_MEDIA_STATE";
      media: ContentMediaSnapshot;
    };

export interface ActivateTabResponse {
  ok: boolean;
  captureState: TabCaptureState;
  errorMessage: string | null;
  status: PopupStatusResponse;
}
