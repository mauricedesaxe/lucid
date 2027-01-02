// Base64 of bytes of any size: String.fromCharCode takes its arguments on the stack, so large
// buffers go through it a chunk at a time.

const chunk = 0x8000;

export function base64(bytes: ArrayBuffer | Uint8Array): string {
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let binary = "";
  for (let i = 0; i < view.byteLength; i += chunk) binary += String.fromCharCode(...view.subarray(i, i + chunk));
  return btoa(binary);
}
