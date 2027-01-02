// wrangler.jsonc bundles these files as Data modules.
declare module "*.mp4" {
  const bytes: ArrayBuffer;
  export default bytes;
}

declare module "*.m4a" {
  const bytes: ArrayBuffer;
  export default bytes;
}

declare module "*.png" {
  const bytes: ArrayBuffer;
  export default bytes;
}
