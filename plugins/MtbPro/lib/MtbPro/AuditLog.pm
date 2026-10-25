package MtbPro::AuditLog;

# Data API の監査ログ1件。
#
# MT のシステムログ（mt_log）とは別に持つ。システムログは Data API から
# 全消しでき（DELETE /sites/:site_id/logs）、読み取りも失敗も残らず、どの
# エンドポイントが呼ばれたのかも分からないため、監査には使えない。
# このテーブルには**消すエンドポイントを作らない**。消えるのは保持期間を
# 過ぎたもの（MtbProAuditRetentionDays、定期タスク）だけ。

use strict;
use warnings;

use base qw(MT::Object);

__PACKAGE__->install_properties(
    {   column_defs => {
            id          => 'integer not null auto_increment',
            blog_id     => 'integer',
            author_id   => 'integer',
            author_name => 'string(255)',
            endpoint_id => 'string(100)',
            method      => 'string(10)',
            path        => 'text',
            params      => 'text',            # JSON。秘密は伏せ、長い値は切り詰める
            files       => 'text',            # JSON。名前・大きさ・SHA-256 だけ
            status      => 'integer',         # HTTP のステータス。0 は完了しなかった
            # error と result は列の名前にできない。error は MT::ErrorHandler の、
            # result は Data::ObjectDriver の結果セットのメソッドと重なり、
            # 書いたつもりで書けず（error）、呼ぶと検索の中で落ちる（result）。
            error_message => 'text',
            result_ref    => 'string(255)',   # 結果のリソース（entry:42 など）
            ip          => 'string(50)',
            user_agent  => 'string(255)',
            note        => 'string(255)',     # X-MTB-Audit-Note（何の作業か）
            duration_ms => 'integer',
        },
        indexes => {
            created_on  => 1,
            author_id   => 1,
            blog_id     => 1,
            endpoint_id => 1,
            status      => 1,
        },
        audit       => 1,
        datasource  => 'mtbpro_audit',
        primary_key => 'id',
    }
);

sub class_label        { MT->translate('Data API Audit Log') }
sub class_label_plural { MT->translate('Data API Audit Logs') }

1;
