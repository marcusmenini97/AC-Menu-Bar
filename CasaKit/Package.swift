// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CasaKit",
    platforms: [.macOS(.v26)],
    products: [
        // Protocolos (Tuya local, RTSP, ONVIF). Usado só pelo app.
        .library(name: "CasaCore", targets: ["CasaCore"]),
        // Tipos leves compartilhados entre o app e a extensão da Central de Controle.
        .library(name: "CasaShared", targets: ["CasaShared"]),
        .executable(name: "casactl", targets: ["casactl"]),
    ],
    targets: [
        .target(name: "CasaShared"),
        .target(name: "CasaCore", dependencies: ["CasaShared"]),
        // Ferramenta de linha de comando para testar o ar real: descobrir, ler e mapear DPs.
        .executableTarget(name: "casactl", dependencies: ["CasaCore"]),
        .testTarget(name: "CasaCoreTests", dependencies: ["CasaCore"]),
    ]
)
