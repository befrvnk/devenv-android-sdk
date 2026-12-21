{
  buildGoModule,
  doCheck ? true,
}:

buildGoModule {
  pname = "sync-android-gradle-integration";
  version = "0.1.0";

  src = ./src;
  vendorHash = null;

  subPackages = [ "cmd/sync-android-gradle-integration" ];

  inherit doCheck;
  checkPhase = ''
    runHook preCheck
    go test ./...
    runHook postCheck
  '';
}
