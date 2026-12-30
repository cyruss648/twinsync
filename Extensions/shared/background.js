import { startBridge } from './bridge.js';

// Register listeners synchronously, before any asynchronous work. Both browsers
// can suspend and later restart an MV3 background context.
startBridge(globalThis.browser ?? globalThis.chrome);
