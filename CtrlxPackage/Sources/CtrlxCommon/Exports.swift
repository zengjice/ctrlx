// Re-export CtrlxCore (which also re-exports CtrlxNetworking and Logging)
// so UI consumers importing CtrlxCommon retain full access to shared
// foundation models and services without import churn.
@_exported import CtrlxCore
