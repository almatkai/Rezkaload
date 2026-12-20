import { plainText, webURL } from "./util.js";

// Only the chosen video variant and rendition reach hls.js. The player loader
// obtains this local manifest via IPC; the two child URLs follow the regular
// bounded HTTP path with the original embed Referer.
export function streamManifest(quality, voiceTitle) {
  if (!quality.audioURL) return null;
  const video = webURL(quality.url), audio = webURL(quality.audioURL);
  const voice = plainText(voiceTitle).replaceAll('"', "’").slice(0, 200) || "Озвучка";
  const bandwidth = Number.isSafeInteger(quality.bandwidth) && quality.bandwidth > 0 ? quality.bandwidth : 1;
  const resolution = [quality.width, quality.height].every((n) => Number.isSafeInteger(n) && n > 0)
    ? `,RESOLUTION=${quality.width}x${quality.height}` : "";
  const codecs = /^[\w.,-]{1,120}$/.test(quality.codecs ?? "") ? `,CODECS="${quality.codecs}"` : "";
  return [
    "#EXTM3U",
    "#EXT-X-VERSION:3",
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="${voice}",DEFAULT=YES,AUTOSELECT=YES,URI="${audio}"`,
    `#EXT-X-STREAM-INF:BANDWIDTH=${bandwidth}${resolution}${codecs},AUDIO="a"`,
    video,
    "",
  ].join("\n");
}
