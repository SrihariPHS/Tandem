export const releases = "https://github.com/SrihariPHS/Tandem/releases";
export function available(tag: unknown, installed: string): string | null {
  if (typeof tag !== "string" || !/^v\d{1,8}\.\d{1,8}\.\d{1,8}$/.test(tag)) throw Error("Invalid release");
  const current = installed.split(".").map(Number);
  for (const [i, part] of tag.slice(1).split(".").entries()) {
    if (+part !== current[i]) return +part > current[i]! ? tag : null;
  }
  return null;
}

export async function checkUpdate(installed: string) {
  const response = await fetch("https://api.github.com/repos/SrihariPHS/Tandem/releases/latest", {
    credentials: "omit", referrerPolicy: "no-referrer", redirect: "error",
    cache: "no-store", signal: AbortSignal.timeout(10000),
  });
  if (!response.ok) throw Error("Release unavailable");
  return available((await response.json()).tag_name, installed);
}
