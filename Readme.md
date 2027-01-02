# docker-mirakurun-epgstation

[Mirakurun](https://github.com/Funkest/Mirakurun) + [EPGStation](https://github.com/Funkest/EPGStation) の Docker コンテナ

[l3tnun/docker-mirakurun-epgstation](https://github.com/l3tnun/docker-mirakurun-epgstation) の fork. Raspberry Pi 4 で稼働中の構成そのものを置く.

## branch

- `fork/main`: 稼働中の構成
- `v2`: upstreamの写し. 変更しない

## upstreamとの違い

- Mirakurun, EPGStation とも fork 版の image を使う
- `docker-compose.yml` と設定ファイルを repo に含める. password は `.env` に置く. 受信 channel の設定は含めない
- カードリーダ `NEC CK1506-02` を使えるようにした (`mirakurun/Info.plist`)
- チューナーを挿し直しても, コンテナの作り直しが要らない. ただし, Mirakurun を動かしたまま全てのチューナーが同時に抜けた時は, `docker compose restart mirakurun` が要る (tuner-watch が通知する)
- `host/`: Raspberry Pi 本体の設定, 監視スクリプト tuner-watch, DB の backup スクリプト db-backup, swap を microSD から memory へ移す zram-swap
- `check-tuners.sh`: チューナーの診断

## 前提条件

- Docker, docker compose の導入が必須
- ホスト上の pcscd は停止する
- チューナーのドライバが適切にインストールされていること. PX-S1UD のファームウェア `/lib/firmware/isdbt_rio.inp` はこの repo に含まない

## 再構築手順

```sh
git clone -b fork/main https://github.com/Funkest/docker-mirakurun-epgstation.git
cd docker-mirakurun-epgstation

cp .env.sample .env
vim .env

# 地域が分かる設定は repo に含まない. 控えから戻す
cp <控え>/channels.yml mirakurun/conf/
cp <控え>/config.local.yml epgstation/config/

# config.yml の作成と image の用意. ffmpeg を source から build するため, Pi では時間が掛かる
./setup.sh
```

DB を backup から戻す場合は, EPGStation を起動する前に行う

```sh
docker compose up -d mysql
docker compose exec -T mysql sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" epgstation' < backup.sql
# db-backup の file (.sql.gz) から戻す場合
zcat epgstation_<日時>.sql.gz | docker compose exec -T mysql sh -c 'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" epgstation'
```

ホスト側の設定

- `host/fstab.append`, `host/smb.conf.append`: それぞれ `/etc/fstab`, `/etc/samba/smb.conf` の末尾に加える. fstab の UUID は `blkid` で調べて書き入れる
- `host/journald-persistent.conf`: `/etc/systemd/journald.conf.d/persistent.conf` に置く
- `host/tuner-watch/`: `tuner-watch.sh` は `/usr/local/bin/`, `.service` と `.timer` は `/etc/systemd/system/`, `tuner-watch.conf.sample` は通知先を記入して `/etc/tuner-watch.conf` (mode 600) に置く
- `host/db-backup/`: 置き場所は tuner-watch と同じで, 設定も `/etc/tuner-watch.conf` を共用する. `sudo systemctl enable --now db-backup.timer` で有効にする. 毎日 3:35 に DB を録画用 SSD の `db-backup/` へ取得し, 14 件を残す. 失敗した時だけ通知する
- `host/zram-swap/`: `zram-swap.service` は `/etc/systemd/system/` に置く. swap を microSD 上の file から圧縮 memory (zram, 1 GB) へ移す. `sudo systemctl disable --now dphys-swapfile && sudo systemctl enable --now zram-swap`. microSD は大量に書き込むと 10 秒ほど応答しなくなり, 録画の packet が欠けることがあるため
- desktop は使わないので起動しない. `sudo systemctl set-default multi-user.target`

## 起動

```sh
sudo docker compose up -d
```

## チャンネルスキャン地上波のみ(取得漏れが出る場合もあるので注意)

```sh
curl -X PUT "http://localhost:40772/api/config/channels/scan"
```

mirakurun の EPG 更新を待ってからブラウザで http://DockerHostIP:8888 へアクセスし動作を確認する

`channels.yml` の控えが無い場合はこれで作る. `config.local.yml` には `channelOrder` と `excludeChannels` を書く (書式は [EPGStation の conf-manual.md](https://github.com/Funkest/EPGStation/blob/fork/main/doc/conf-manual.md#channelorder) を参照)

## 停止

```sh
sudo docker compose down
```

## 更新

```sh
# mirakurunとdbを更新. mirakurunの版はdocker-compose.ymlのtagで決まる
sudo docker compose pull mirakurun mysql
# epgstationを更新
sudo docker pull ghcr.io/funkest/epgstation-fork:debian
sudo docker compose build epgstation
# 最新のイメージを元に起動
sudo docker compose up -d
```

## 設定

### Mirakurun

* ポート番号: 40772

### EPGStation

* ポート番号: 8888
* ポート番号: 8889

### 各種ファイル保存先

* 録画データ

```/home/user/Videos```

* サムネイル

```./epgstation/thumbnail```

* 予約情報と HLS 配信時の一時ファイル

```./epgstation/data```

* EPGStation 設定ファイル

```./epgstation/config```

* EPGStation のログ

```./epgstation/logs```

## v1からの移行について

[docs/migration.md](docs/migration.md)を参照
