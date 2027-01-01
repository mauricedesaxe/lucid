// wrangler.jsonc bundles .mp4 files as Data modules.
declare module "*.mp4" {
  const bytes: ArrayBuffer;
  export default bytes;
}
