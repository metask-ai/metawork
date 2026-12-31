// What macOS's code signing tools print, read the same way for the local
// development signature (scripts/dev.mjs, Apple Development) and for the
// distribution signature (scripts/package-macos.mjs, Developer ID). Each of
// them keeps its own policy: which identity it accepts, where it finds it,
// and how it signs and verifies (docs/macos-distribution.md).

/** `security find-identity -v` output as `{ fingerprint, name }` pairs. */
export function parseCodeSigningIdentities(output) {
  const identities = [];
  for (const line of output.split(/\r?\n/u)) {
    const match = line.match(/^\s*\d+\)\s+([0-9a-f]{40})\s+"([^"]+)"\s*$/iu);
    if (match) {
      identities.push({ fingerprint: match[1].toUpperCase(), name: match[2] });
    }
  }
  return identities;
}

/**
 * The one identity in `output` whose name `policy.accepts`, or the one of
 * them with the configured fingerprint. `policy.kind` names the identity a
 * failure is about.
 */
export function selectCodeSigningIdentity(
  output,
  policy,
  configuredFingerprint = null,
) {
  const candidates = parseCodeSigningIdentities(output).filter(({ name }) =>
    policy.accepts(name),
  );
  const matching = configuredFingerprint
    ? candidates.filter(
        ({ fingerprint }) =>
          fingerprint === configuredFingerprint.toUpperCase(),
      )
    : candidates;
  if (matching.length !== 1) {
    const qualifier = configuredFingerprint
      ? ` matching configured fingerprint ${configuredFingerprint.toUpperCase()}`
      : "";
    throw new Error(
      `Expected exactly one valid ${policy.kind} Code Signing identity${qualifier}, found ${matching.length}. See docs/macos-distribution.md.`,
    );
  }
  return matching[0];
}

export function parseCodeDirectoryIdentifier(output) {
  const match = output.match(/^Identifier=(.+)$/mu);
  if (!match) throw new Error("codesign output did not contain Identifier");
  return match[1].trim();
}

export function parseTeamIdentifier(output) {
  const match = output.match(/^TeamIdentifier=(.+)$/mu);
  if (!match) throw new Error("codesign output did not contain TeamIdentifier");
  const teamId = match[1].trim();
  if (!/^[A-Z0-9]{10}$/u.test(teamId)) {
    throw new Error(
      `code signature has no Apple-issued Team Identifier: ${teamId}`,
    );
  }
  return teamId;
}

/**
 * The code requirement that binds a signature to `identifier`, Apple's
 * anchor, the Team and the one certificate named `identityName`, which
 * `policy.accepts`.
 */
export function certificateRequirement(
  identifier,
  teamId,
  identityName,
  policy,
) {
  if (
    !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/u.test(identifier) ||
    !/^[A-Z0-9]{10}$/u.test(teamId) ||
    !policy.accepts(identityName) ||
    /["\\]/u.test(identityName)
  ) {
    throw new Error(
      `cannot build the ${policy.kind} requirement from invalid identity metadata`,
    );
  }
  return `identifier "${identifier}" and anchor apple generic and certificate leaf[subject.OU] = ${teamId} and certificate leaf[subject.CN] = "${identityName}"`;
}
