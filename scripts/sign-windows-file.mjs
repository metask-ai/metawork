import path from "node:path";
import {
  signWindowsFile,
  windowsSigningConfiguration,
} from "./package-windows.mjs";

const [file] = process.argv.slice(2);
if (process.argv.length !== 3 || !file)
  throw new Error("Expected one SDK signing target");
await signWindowsFile(
  windowsSigningConfiguration({ signing: "required" }),
  path.resolve(file),
  "Windows distribution signing",
);
