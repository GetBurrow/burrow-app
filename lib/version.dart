/// Set by the release build (`--dart-define=BURROW_VERSION=1.2.3+4`).
const appVersion = String.fromEnvironment(
  'BURROW_VERSION',
  defaultValue: 'dev',
);
