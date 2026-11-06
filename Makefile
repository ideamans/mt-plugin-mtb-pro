# テスト用 MT へ配ります。既定値は AWS Marketplace の Movable Type AMI に合わせてあります。
#
# 置き換えてから確かめる順番にしないこと。Starman は --max-requests ごとにワーカーを
# 作り直すので、壊れたファイルを置いた時点で再起動を待たずに読まれ、MT ごと起動
# しなくなる（config.yaml の説明文の ": " で実際に落ちた）。PluginPath の外の一時ディレクトリに置いて
# 確かめ、通ったものだけを差し替える。
HOST       ?=
PLUGIN_DIR ?= /data/file/plugins
MT_HOME    ?= /app/movabletype
OWNER      ?= www:www
RESTART    ?= sudo systemctl restart movabletype
STAGE      := /tmp/mtbpro-stage/MtbPro
# 監査ログのテーブル（schema_version）を変えたら、差し替えのあとにアップグレードが要る。
# ADMIN にシステム管理者のサインイン名を渡すと tools/upgrade を流す。
ADMIN      ?=
WWW_USER   ?= www

# テスト。MT 本体のテスト基盤（MT::Test::Env / MT::Test::DataAPI）で、本体の CI と同じ
# イメージの中で prove を流す。MT 本体と MTBlockEditor のソースは .cache/ に取ってくる
# （本体の plugins/ に MtbPro と MTBlockEditor を重ねて置く）。
MT_REF     ?= mt9.0.9
BE_REF     ?= v1.3.3
TEST_IMAGE ?= movabletype/test:fedora43
TESTS      ?= plugins/MtbPro/t
CACHE      := .cache

.PHONY: deploy check need-host test test-env

need-host:
	@test -n "$(HOST)" || (echo "HOST=user@host を指定してください" >&2; exit 2)

# DIR に置いたプラグインを、MT と同じ YAML::Syck と perl -c で確かめる。
check: need-host
	ssh $(HOST) 'set -e; D=$(or $(DIR),$(PLUGIN_DIR)/MtbPro); cd $(MT_HOME); \
	  sudo perl -Iextlib -MYAML::Syck -e "YAML::Syck::LoadFile(shift) or die" $$D/config.yaml; \
	  for f in $$(find $$D/lib -name "*.pm"); do sudo perl -Ilib -Iextlib -I$$D/lib -c $$f; done'

deploy: need-host
	tar czf - -C plugins --exclude MtbPro/t MtbPro | ssh $(HOST) 'set -e; sudo rm -rf $(STAGE); sudo mkdir -p $(STAGE); sudo tar xzf - -C $(STAGE) --strip-components=1'
	$(MAKE) check HOST=$(HOST) DIR=$(STAGE) MT_HOME=$(MT_HOME)
	ssh $(HOST) 'set -e; sudo chown -R $(OWNER) $(STAGE); sudo rm -rf $(PLUGIN_DIR)/MtbPro; sudo mv $(STAGE) $(PLUGIN_DIR)/MtbPro; \
	  if [ -n "$(ADMIN)" ]; then cd $(MT_HOME) && sudo -u $(WWW_USER) perl -Ilib -Iextlib tools/upgrade --name $(ADMIN); fi; \
	  $(RESTART)'

test-env:
	@test -d $(CACHE)/movabletype || git clone -q --depth 1 --branch $(MT_REF) https://github.com/movabletype/movabletype.git $(CACHE)/movabletype
	@test -d $(CACHE)/MTBlockEditor || git clone -q --depth 1 --branch $(BE_REF) https://github.com/movabletype/mt-plugin-MTBlockEditor.git $(CACHE)/MTBlockEditor

test: test-env
	docker run --rm --platform linux/amd64 \
	  -v $(CURDIR)/$(CACHE)/movabletype:/mt \
	  -v $(CURDIR)/plugins/MtbPro:/mt/plugins/MtbPro \
	  -v $(CURDIR)/$(CACHE)/MTBlockEditor/plugins/MTBlockEditor:/mt/plugins/MTBlockEditor \
	  -w /mt $(TEST_IMAGE) bash -c "prove -lr -PMySQLPool=MT::Test::Env -It/lib $(TESTS)"

# 購入者に渡す zip（dist/MtbPro-<版>.zip）。展開した MtbPro を MT の plugins/ に置く。t/（テスト）は入れない
VERSION := $(shell sed -n 's/^version: *//p' plugins/MtbPro/config.yaml | head -1)
.PHONY: dist
dist:
	rm -rf dist/MtbPro dist/MtbPro-$(VERSION).zip && mkdir -p dist/MtbPro
	cp -R plugins/MtbPro/config.yaml plugins/MtbPro/lib dist/MtbPro/
	cp LICENSE dist/MtbPro/
	find dist/MtbPro -name .DS_Store -delete
	cd dist && zip -qr MtbPro-$(VERSION).zip MtbPro
	@echo dist/MtbPro-$(VERSION).zip
