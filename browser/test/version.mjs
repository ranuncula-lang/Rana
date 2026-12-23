// The version markers of the tests, read from Driver.version (rana/shared/src/main/scala/rana/Driver.scala), or given as
// RANA_VERSION for another version, so that no
// expected result holds a version: {VERSION} is rana's version (0.16.2), {LANGUAGE_VERSION} the language
// version (Major.Minor, 0.12).
import { readFileSync } from "node:fs";

const driver = readFileSync(new URL("../../rana/shared/src/main/scala/rana/Driver.scala", import.meta.url), "utf8");
const m = driver.match(/^\s*val version = "([^"]+)"/m);
if (!m) throw new Error("browser/test/version.mjs: no `val version = \"...\"` in Driver.scala");
export const VERSION = process.env.RANA_VERSION ?? m[1];
export const LANGUAGE_VERSION = VERSION.split("-")[0].split(".").slice(0, 2).join(".");
export const fillVersion = (s) => s.replaceAll("{VERSION}", VERSION).replaceAll("{LANGUAGE_VERSION}", LANGUAGE_VERSION);
