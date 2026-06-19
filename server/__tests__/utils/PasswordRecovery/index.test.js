/* eslint-env jest */
// Regression test for the `uuid` upgrade (transitive 8.x/9.x/10.x -> 11.1.1 via
// the server/package.json `resolutions` pin) and the existing direct `uuid`
// ^11.1.1 dependency.
//
// PasswordRecovery is a real first-party consumer of uuid: it GENERATES recovery
// codes with `uuid.v4()` and later ACCEPTS them only if `uuid.validate()` agrees
// they are valid v4 strings. That round-trip (generate -> validate) is the exact
// integration point that a breaking change in uuid's v4 output format or its
// validate() implementation would silently break, so we drive the genuine module
// end-to-end here. Only the database models are mocked; bcryptjs and uuid run for
// real so the test stays offline and deterministic but still exercises uuid.
const { validate: uuidValidate } = require("uuid");

// In-memory stand-in for the recovery-code table populated by the real module.
const codeStore = { hashes: [] };

jest.mock("../../../models/user", () => ({
  User: {
    _update: jest.fn(async () => ({ user: true })),
    get: jest.fn(async () => ({ id: 42, username: "alice" })),
    update: jest.fn(async () => ({ error: null })),
  },
}));

jest.mock("../../../models/passwordRecovery", () => ({
  RecoveryCode: {
    // Capture the bcrypt hashes the module derives from the uuid codes.
    createMany: jest.fn(async (rows) => {
      codeStore.hashes = rows.map((r) => r.code_hash);
      return { error: null };
    }),
    hashesForUser: jest.fn(async () => codeStore.hashes),
    deleteMany: jest.fn(async () => {}),
  },
  PasswordResetToken: {
    create: jest.fn(async () => ({
      passwordResetToken: { token: "reset-token-xyz" },
      error: null,
    })),
    findUnique: jest.fn(async () => null),
    deleteMany: jest.fn(async () => {}),
  },
}));

const {
  generateRecoveryCodes,
  recoverAccount,
} = require("../../../utils/PasswordRecovery");
const { RecoveryCode } = require("../../../models/passwordRecovery");

const UUID_V4 =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

describe("PasswordRecovery uuid integration", () => {
  beforeEach(() => {
    codeStore.hashes = [];
    jest.clearAllMocks();
  });

  test("generateRecoveryCodes emits genuine uuid v4 codes that uuid.validate accepts", async () => {
    const codes = await generateRecoveryCodes(42);

    expect(codes).toHaveLength(4);
    // Every code the module produced must be a real, structurally-valid v4 uuid.
    for (const code of codes) {
      expect(code).toMatch(UUID_V4);
      expect(uuidValidate(code)).toBe(true);
    }
    // The codes must be unique (uuid v4 randomness) and hashed before storage.
    expect(new Set(codes).size).toBe(4);
    expect(RecoveryCode.createMany).toHaveBeenCalledTimes(1);
    expect(codeStore.hashes).toHaveLength(4);
    expect(codeStore.hashes).not.toContain(codes[0]); // stored value is hashed, not plaintext
  });

  test("recoverAccount validates uuid-format codes and round-trips a generated pair", async () => {
    // Generate real codes, then hand two of them back to the recovery flow. This
    // only succeeds if uuid.validate() recognizes the same strings uuid.v4()
    // produced — i.e. the generate/validate contract held across the upgrade.
    const codes = await generateRecoveryCodes(42);

    const result = await recoverAccount("alice", [codes[0], codes[1]]);

    expect(result.success).toBe(true);
    expect(result.resetToken).toBe("reset-token-xyz");
  });

  test("recoverAccount rejects non-uuid codes (uuid.validate is the gatekeeper)", async () => {
    await generateRecoveryCodes(42);

    // These are not valid uuids, so uuid.validate() must filter them out before
    // any bcrypt comparison, yielding fewer than the required 2 valid codes.
    const result = await recoverAccount("alice", ["not-a-uuid", "also-bogus"]);

    expect(result.success).toBe(false);
    expect(result.error).toMatch(/Invalid recovery codes/i);
  });
});
