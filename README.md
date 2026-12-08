# Casa

App de barra de menus para macOS 26+ que controla o **ar-condicionado Elgin Wi-Fi**, com controles na **Central de Controle**.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
  <img src="docs/popover-light.png" width="340" alt="Popover do Casa: ar ligado no modo Frio a 23°, ventilação média">
</picture>

- **Ar**: liga e desliga, temperatura (arraste a barra ou use − e +), vento animado saindo do aparelho quando está ligado, modo, ventilação (arraste a barra) e extras (oscilar, sono, eco, display…). Aparência clara por padrão; dá para trocar em *Ajustes → Geral*.
- **Central de Controle**: *Ar-condicionado* (liga/desliga mostrando a temperatura), *Ar +1°* e *Ar −1°*.
- **Atalhos/Siri**: "Ligar o ar", "Desligar o ar" e "Ajustar o ar para X °C".
- **API local** em `127.0.0.1:47823` para scripts, Raycast ou um servidor MCP.
- **Câmera Tapo**: pronta no código (RTSP + ONVIF), mas **desligada por enquanto**. Para ligar, mude `Features.camera` em `CasaKit/Sources/CasaShared/SharedState.swift` e devolva o `CameraControl()` em `CasaControls/CasaControls.swift`.

## Qual app o seu ar usa?

Os ares Elgin Wi-Fi vêm com um de dois módulos, e o Casa fala com os dois (*Ajustes → Ar-condicionado → Tipo de conexão*):

| App do ar | Módulo | Como o Casa conversa |
|---|---|---|
| **Elgin Air** | AUX (pacote `cn.com.auxgroup.elgin.new`) | Pela **nuvem da AUX**, como o app. É a mesma nuvem do app **AC Freedom**. |
| **Elgin Smart** | Tuya | Direto pela **rede local** (protocolo Tuya 3.3, 3.4 ou 3.5). |

## Elgin Air (nuvem AUX)

O módulo novo da AUX não aceita comandos pela rede local: só pela nuvem. A API dessa nuvem não é documentada; o Casa usa o mesmo caminho das integrações abertas [ha-aux-cloud](https://github.com/maeek/ha-aux-cloud) e [ac_freedom](https://github.com/azadaydinli/ac_freedom). Ela pode mudar sem aviso.

1. No Casa: **Ajustes → Ar-condicionado → Elgin Air (nuvem)**.
2. Região **Américas**, e o e-mail e a senha do app Elgin Air → **Entrar e buscar aparelhos**.
3. Escolha o ar → **Salvar e conectar**.

**Se o login falhar com a senha certa**, a conta do Elgin Air provavelmente pertence a um "cliente" diferente do AC Freedom dentro da nuvem AUX. Nesse caso, instale o **AC Freedom** (app oficial da AUX, fabricante do módulo), crie uma conta, adicione o ar nele e use essa conta no Casa.

**Se o app do celular começar a deslogar sozinho**, a nuvem pode estar aceitando só uma sessão por conta. Crie uma segunda conta, compartilhe o ar com ela pelo app e use a segunda conta no Casa (aparelhos compartilhados também são listados).

O estado é consultado a cada 45 s, logo depois de cada comando e ao abrir o popover.

### Testar pelo Terminal

```bash
cd CasaKit
swift run casactl aux-devices --user seu@email.com
swift run casactl aux-status --user seu@email.com --device ID_DO_APARELHO
```

A senha é pedida sem aparecer na tela. O `aux-status` mostra todos os parâmetros: `pwr` (liga), `temp` (alvo ×10), `envtemp` (ambiente ×10), `ac_mode` (0 frio, 1 quente, 2 seco, 3 ventilar, 4 auto), `ac_mark` (ventilação 0 auto, 1 baixa, 2 média, 3 alta, 4 turbo, 5 silencioso).

## Elgin Smart (Tuya local)

O módulo Tuya aceita comandos pela rede local; o único segredo é a **Local Key** de 16 caracteres, obtida **uma vez** pela nuvem da Tuya.

1. **Passe o ar para o app Smart Life** (um aparelho só fica numa conta, então ele sai do Elgin Smart).
2. **Crie um projeto em [platform.tuya.com](https://platform.tuya.com)** (grátis): *Cloud → Create Cloud Project*, tipo *Smart Home*, data center **Western America**.
3. No projeto: *Devices → Link App Account → Add App Account* e escaneie o QR com o Smart Life.
4. No Mac:
   ```bash
   python3 -m pip install tinytuya
   python3 -m tinytuya wizard
   ```
   O assistente gera o `devices.json` com ID, Local Key, IP, versão e o **mapa de DPs**.
5. No Casa: **Ajustes → Ar-condicionado → Elgin Smart (local) → Importar devices.json…** e **Salvar e conectar**.

Pelo Terminal: `swift run casactl discover`, `casactl status` e `casactl watch` (este mostra cada DP que muda quando você aperta o controle remoto).

## Central de Controle

Central de Controle → **Editar controles** → procure **Casa** e arraste os controles. Eles também podem ir direto para a barra de menus.
O app precisa estar aberto (ative *Ajustes → Geral → Abrir ao iniciar a sessão*).

## API local

```bash
TOKEN=$(defaults read com.seunome.Casa api.token)   # use o seu CASA_BUNDLE_PREFIX
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:47823/v1/ac
curl -s -X POST -H "Authorization: Bearer $TOKEN" -d '{"power":true,"target":23,"mode":"cold"}' http://127.0.0.1:47823/v1/ac
```

Campos aceitos no POST: `power`, `toggle`, `target`, `targetDelta`, `mode`, `fan`. A API só escuta no próprio Mac, exige o token e recusa requisições de navegadores.

## Compilar

Abra `Casa.xcodeproj` no Xcode 27 e rode o esquema **Casa**, ou:

```bash
xcodebuild -project Casa.xcodeproj -scheme Casa -configuration Release -derivedDataPath build -allowProvisioningUpdates build
open build/Build/Products/Release/Casa.app
```

Antes de compilar, configure a sua conta Apple:

```bash
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

e preencha `DEVELOPMENT_TEAM` (o seu Team ID) e `CASA_BUNDLE_PREFIX` (por exemplo `com.seunome`). O `Local.xcconfig` fica fora do git. O App Group, os identificadores de bundle e os entitlements saem desses dois valores.

Para usar no dia a dia, copie `Casa.app` para `/Applications`.

## Estrutura

```
Casa/                 app (SwiftUI, barra de menus, Ajustes, API local, App Intents)
CasaControls/         extensão WidgetKit com os controles da Central de Controle
CasaKit/              pacote Swift
  Sources/CasaCore/   nuvem AUX, protocolo Tuya local, descoberta UDP, RTSP/RTP, ONVIF PTZ
  Sources/CasaShared/ tipos compartilhados entre o app e a extensão
  Sources/casactl/    ferramenta de terminal (aux-*, discover, status, watch, set, probe-camera, demo-camera)
  Tests/              testes (vetores do tinytuya, aparelho simulado, RTSP ponta a ponta)
Tools/                mock_aux_cloud.py (nuvem AUX simulada), mock_tuya_device.py (ar Tuya simulado) e gerador de ícone
```

### Testes

```bash
cd CasaKit && swift test
```

Para incluir os testes contra os simuladores, crie um venv com `tinytuya` e `cryptography` e aponte `CASA_MOCK_PYTHON` para esse Python.

### Desenvolver sem os aparelhos (só Debug)

```bash
python3 Tools/mock_aux_cloud.py --port 18080 &
CASA_DEV_AUX="http://127.0.0.1:18080,casa@example.com,segredo,00000000000000000000a043b0aabbcc" \
build/Build/Products/Debug/Casa.app/Contents/MacOS/Casa
```

Para o Tuya: `python3 Tools/mock_tuya_device.py --version 3.4 --port 16668` e `CASA_DEV_AC="eb0123456789abcdefgh,0123456789abcdef,127.0.0.1,3.4,16668"`.

## Licença

[MIT](LICENSE)
