// Conversion between the server's UTF-8 byte offsets and indexes in the page's text

// A Map from each UTF-8 byte offset in some text to the matching index in the text
export function indexesOfBytes(text) {
  const at = new Map();
  let bytes = 0;
  for (let i = 0; i < text.length; ) {
    at.set(bytes, i);
    const c = text.codePointAt(i);
    bytes += c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
    i += c > 0xFFFF ? 2 : 1;
  }
  at.set(bytes, text.length);
  return at;
}
