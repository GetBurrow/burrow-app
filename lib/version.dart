/// Set by the release build (`--dart-define=BURROW_VERSION=1.2.3`).
const appVersion = String.fromEnvironment(
  'BURROW_VERSION',
  defaultValue: 'dev',
);

/// Build number, set alongside [appVersion] (`--dart-define=BURROW_BUILD=4`).
const appBuild = int.fromEnvironment('BURROW_BUILD');
