/* eslint-env jest */
// Regression test for the `dompurify` upgrade (3.3.3 -> 3.4.x) in server/.
// dompurify is a direct server dependency without a dedicated first-party
// wrapper module, so we guard its core security contract directly using the
// same server-side construction the library documents (dompurify + jsdom).
// A breaking change to the factory signature or the sanitization defaults
// (e.g. failing to strip scripts / event handlers) would surface here.
const createDOMPurify = require("dompurify");
const { JSDOM } = require("jsdom");

describe("dompurify XSS sanitization (server-side via jsdom)", () => {
  let DOMPurify;

  beforeAll(() => {
    const { window } = new JSDOM("");
    DOMPurify = createDOMPurify(window);
  });

  test("exposes a callable sanitize() after construction with a jsdom window", () => {
    expect(typeof DOMPurify.sanitize).toBe("function");
  });

  test("strips <script> tags while preserving safe markup", () => {
    const clean = DOMPurify.sanitize("<b>hi</b><script>alert(1)</script>");
    expect(clean).toContain("<b>hi</b>");
    expect(clean.toLowerCase()).not.toContain("<script");
  });

  test("strips inline event handlers", () => {
    const clean = DOMPurify.sanitize('<img src="x" onerror="alert(1)">');
    expect(clean.toLowerCase()).not.toContain("onerror");
  });

  test("removes javascript: URIs from anchors", () => {
    const clean = DOMPurify.sanitize('<a href="javascript:alert(1)">x</a>');
    expect(clean.toLowerCase()).not.toContain("javascript:");
  });
});
