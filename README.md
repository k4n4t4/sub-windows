# sub-windows

PC にインストールされている別の Windows を、QEMU を使って仮想マシンとして起動する PowerShell スクリプトです。

仮想マシン用に Windows をインストールし直す必要はありません。普段はネイティブで起動している Windows を、必要に応じて別の Windows 上から起動できます。

> [!WARNING]
> このスクリプトは主に ChatGPT によって作成されています。ChatGPT は誤ったコードや説明を生成することがあり、このスクリプトについても十分な検証が行われているわけではありません。
>
> 物理ディスクに直接アクセスするため、不具合によってデータの消失や Windows の起動不能が発生する可能性があります。コードを鵜呑みにせず、内容を確認し、必要なバックアップを取ったうえで使用してください。

## 機能

- BCD からインストール済みの Windows を検出
- QEMU + WHPX によるハードウェア仮想化
- ホスト CPU モデルの利用
- Hyper-V Enlightenments
- 物理パーティションへの直接アクセス
- 変更を破棄する Snapshot モード
- 変更を保存する Persistent モード
- 仮想マシン専用の UEFI ブート環境
- CPU やメモリなどの構成変更
- セットアップの解除

## 動作環境

- Windows
- Windows PowerShell 5.1
- 管理者権限
- ハードウェア仮想化に対応した CPU
- QEMU
- Windows Hypervisor Platform（WHPX）
- UEFI / GPT 環境
- 起動対象となる別の Windows インストール
- Windows インストール ISO

BIOS / UEFI でハードウェア仮想化を有効にしておく必要があります。

## 準備

以下の操作は管理者権限の PowerShell で行ってください。

### QEMU のインストール

```powershell
winget install --id SoftwareFreedomConservancy.QEMU -e
```

### Windows Hypervisor Platform の有効化

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All
```

有効化したら Windows を再起動します。

```powershell
Restart-Computer
```

再起動後、機能が有効になっていることを確認します。

```powershell
Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform
```

QEMU が WHPX に対応していることも確認してください。

```powershell
& "$env:ProgramFiles\qemu\qemu-system-x86_64.exe" -accel help
```

出力に `whpx` が含まれていれば、QEMU に WHPX のサポートが組み込まれています。

### UEFI ファームウェアの確認

QEMU のインストール先に以下のファイルがあることを確認してください。

- `edk2-x86_64-code.fd`
- `edk2-i386-vars.fd`

```powershell
Get-ChildItem "$env:ProgramFiles\qemu" -Recurse -Filter "edk2-*.fd"
```

QEMU の配布パッケージによっては、`edk2-i386-vars.fd` が含まれていない場合があります。

不足している場合は、互換性のあるファームウェアを取得して QEMU の `share` ディレクトリに配置してください。

QEMU 11.2.0 では、以下の方法で取得したファームウェアを使用して起動できることを確認しています。

Python がインストールされていない場合は、先にインストールします。

```powershell
winget install --id Python.Python.3.12 -e
```

ファームウェアを取得します。

```powershell
python -c "import urllib.request,base64,bz2,pathlib; d=bz2.decompress(base64.b64decode(urllib.request.urlopen('https://qemu.googlesource.com/qemu/+/refs/heads/stable-10.0/pc-bios/edk2-i386-vars.fd.bz2?format=TEXT').read())); assert len(d)==540672; pathlib.Path(r'C:\Program Files\qemu\share\edk2-i386-vars.fd').write_bytes(d)"
```

このコマンドは QEMU が標準のインストール先にあることを前提としています。また、すべての QEMU バージョンとの互換性を保証するものではありません。

必要なファイルが既に存在する場合、この操作は不要です。

### Windows インストール ISO の準備

Microsoft の公式サイトから Windows インストール ISO を取得してください。

https://www.microsoft.com/software-download/windows11

ISO は仮想マシンのブート環境を構築するために使用します。セットアップが完了すれば、通常の起動時には必要ありません。

### リポジトリの取得

```powershell
git clone https://github.com/k4n4t4/sub-windows.git
```

```powershell
cd sub-windows
```

## 使い方

管理者権限の PowerShell で `vm.ps1` を実行します。

### Windows の一覧を表示する

```powershell
.\vm.ps1 -Action ListWindows
```

BCD に登録されている Windows の一覧を表示します。

詳細情報を確認する場合は `-Detailed` を指定してください。

```powershell
.\vm.ps1 -Action ListWindows -Detailed
```

### セットアップ

```powershell
.\vm.ps1 -Action Setup
```

画面の指示に従って、起動対象の Windows をセットアップします。

対象の Windows、CPU 数、メモリ容量、ISO などを直接指定することもできます。

```powershell
.\vm.ps1 -Action Setup -WindowsName "Windows 11 Sub" -Cpu 8 -Memory 16384 -Iso "C:\ISO\Windows11.iso"
```

`Windows 11 Sub` は例です。実際の名前は `ListWindows` で確認してください。

セットアップ中は、対象 Windows の休止状態の無効化や Windows PE でのブート環境の構築など、一部の操作を手動で行う必要があります。

### 起動

```powershell
.\vm.ps1 -Action Start
```

起動対象を指定する場合：

```powershell
.\vm.ps1 -Action Start -WindowsName "Windows 11 Sub"
```

終了する際は、ゲスト Windows を通常どおりシャットダウンしてください。

### 状態の確認

```powershell
.\vm.ps1 -Action Status
```

動作環境や構成を確認する場合：

```powershell
.\vm.ps1 -Action Check
```

## ディスクモード

### Snapshot

既定のモードです。

物理パーティションを読み込み元として使用し、仮想マシン内での変更を一時的な QCOW2 オーバーレイに保存します。正常終了時にオーバーレイが破棄されるため、元の Windows パーティションに変更が残りません。

```powershell
.\vm.ps1 -Action SetMode -Mode Snapshot
```

### Persistent

物理パーティションに直接読み書きするモードです。

仮想マシン内でインストールしたソフトウェアや変更した設定、保存したファイルなどは、ネイティブ起動時にも反映されます。

```powershell
.\vm.ps1 -Action SetMode -Mode Persistent
```

起動時にモードを指定することもできます。

```powershell
.\vm.ps1 -Action Start -Mode Persistent
```

> [!CAUTION]
> Persistent モードでの変更は実際の Windows パーティションに書き込まれます。Snapshot モードに切り替えても、それまでの変更は元に戻りません。

## 構成の変更

セットアップ後でも、`Configure` を使用して仮想マシンの構成を変更できます。

```powershell
.\vm.ps1 -Action Configure -Cpu 8 -Memory 16384
```

指定した項目のみが変更されます。構成を変更するためにセットアップをやり直す必要はありません。

### 既定値

| 項目 | 既定値 |
|---|---|
| アクセラレーター | WHPX |
| マシンタイプ | Q35 |
| CPU モデル | host |
| vCPU 数 | 1 |
| メモリ | 4096 MB |
| VRAM | 128 MB |
| 3D アクセラレーション | Off |
| ホスト I/O キャッシュ | On |
| 準仮想化 | HyperV |
| NonRotational | 未指定 |
| TPM | Off |
| ディスクモード | Snapshot |
| データ保存先 | `vm-data/` |

### 設定例

CPU と準仮想化：

```powershell
.\vm.ps1 -Action Configure -CpuModel host -Cpu 8 -ParavirtProvider HyperV
```

メモリ：

```powershell
.\vm.ps1 -Action Configure -Memory 16384
```

VRAM：

```powershell
.\vm.ps1 -Action Configure -VRam 128
```

ストレージ：

```powershell
.\vm.ps1 -Action Configure -HostIOCache On -NonRotational On
```

## セットアップの解除

仮想マシンをシャットダウンしてから実行してください。

```powershell
.\vm.ps1 -Action UndoSetup
```

仮想マシンの登録を解除し、対象パーティションのオンライン・オフライン状態をセットアップ前の状態に戻します。

構成データは `vm-data/_undo/` に退避されます。元の Windows インストールは削除されません。

Persistent モードで書き込まれたデータや、セットアップ時に変更した休止状態の設定は元に戻りません。

## コマンド一覧

| Action | 説明 |
|---|---|
| `Help` | ヘルプを表示 |
| `ListWindows` | Windows の一覧を表示 |
| `Status` | 登録状態を表示 |
| `Check` | 動作環境と構成を確認 |
| `Setup` | セットアップ |
| `Start` | 仮想マシンを起動 |
| `SetMode` | ディスクモードを変更 |
| `Configure` | 仮想マシンの構成を変更 |
| `Online` | 対象パーティションをオンラインにする |
| `Offline` | 対象パーティションをオフラインにする |
| `UndoSetup` | セットアップを解除 |

各コマンドの引数や詳細な使い方はヘルプを参照してください。

```powershell
.\vm.ps1 -Action Help
```

## ディレクトリ構成

```text
sub-windows/
├── vm.ps1
├── README.md
├── LICENSE
├── .gitignore
├── iso/
└── vm-data/
```

`iso/` は ISO ファイルの保存先として任意で使用できます。

`vm-data/` はセットアップ時に生成され、仮想マシンの構成や仮想ディスクなどが保存されます。

どちらも Git の管理対象外です。

## 制限事項

- 物理 GPU や PCIe デバイスのパススルーには対応していません。
- `-cpu host` を使用しますが、ゲストに公開される CPU 機能は WHPX の仕様に依存します。
- 物理パーティションに直接アクセスしますが、ストレージコントローラー自体をパススルーするわけではありません。
- TPM は既定で無効です。一般的な Windows 版 QEMU では TPM バックエンドが利用できない場合があります。
- 3D アクセラレーションの動作は保証されません。
- ネイティブ起動時と仮想マシン起動時でハードウェア構成が異なるため、Windows のライセンス認証などに影響する場合があります。

## 注意事項

対象 Windows の休止状態と高速スタートアップは無効にしてください。休止状態のまま仮想マシンとして起動すると、ファイルシステムが破損する可能性があります。

また、ホストとゲストから同じパーティションに同時にアクセスしないでください。

BitLocker を使用している場合は、事前に回復キーを確認してください。

Snapshot モードもバックアップの代わりにはなりません。重要なデータは別のストレージにバックアップしておくことを推奨します。

## ライセンス

CC0 1.0 Universal

詳細は [LICENSE](LICENSE) を参照してください。
