/* eslint-env jest */
// Regression test for the `joi` major upgrade (17.x -> 18.x) in server/.
// User.checkPasswordComplexity is the real first-party consumer of joi (via
// joi-password-complexity, which declares joi as a peer). A breaking change to
// joi's schema/validation API would surface here.
const { User } = require("../../models/user");

describe("User.checkPasswordComplexity (joi integration)", () => {
  const OLD_ENV = process.env;

  beforeEach(() => {
    process.env = { ...OLD_ENV };
  });

  afterAll(() => {
    process.env = OLD_ENV;
  });

  test("rejects a password shorter than the minimum length", () => {
    const res = User.checkPasswordComplexity("abc");
    expect(res.checkedOK).toBe(false);
    expect(res.error).toMatch(/at least 8 characters/i);
  });

  test("accepts a password meeting the default requirements", () => {
    const res = User.checkPasswordComplexity("abcdefgh");
    expect(res.checkedOK).toBe(true);
    expect(res.error).toMatch(/no error/i);
  });

  test("honors the PASSWORDMINCHAR env override through the joi schema", () => {
    process.env.PASSWORDMINCHAR = "12";
    const res = User.checkPasswordComplexity("abcdefgh"); // 8 chars < 12
    expect(res.checkedOK).toBe(false);
    expect(res.error).toMatch(/at least 12 characters/i);
  });
});
