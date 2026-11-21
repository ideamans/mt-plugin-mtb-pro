#!/usr/bin/perl
# Data API の監査ログ（記録・読む口・保持期間による削除）。
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../../../t/lib", "$FindBin::Bin/lib";
use Test::More;
use MT::Test::Env;
our $test_env;

BEGIN {
    $test_env = MT::Test::Env->new;
    $ENV{MT_CONFIG} = $test_env->config_file;
}

use File::Spec;
use MT::Test::DataAPI;
use MT::Test::Permission;
use MtbProTest qw(user_with body_of last_log_message open_endpoints);

$test_env->prepare_fixture('db_data');
open_endpoints();    # 既定は閉じている（安全側）。管理画面で「すべて許可」にしたのと同じにする

my $blog = MT->model('blog')->load(1);


use Digest::SHA ();
use MtbPro::Audit;

my $model = MT->model('mtbpro_audit');
my $writer = user_with( 'mtbpro_writer', $blog->id, qw(create_post) );
my $upload = $test_env->save_file( 'upload/photo.txt', "hello\n" );

sub last_row { $model->load( { endpoint_id => $_[0] }, { sort => 'id', direction => 'descend', limit => 1 } ) }
sub json { MT::Util::from_json( $_[0] || 'null' ) }

my ( $count_before_read, $started );

test_data_api(
    [   {   note         => '書き込みを記録する（誰が・どれを・結果）',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true' },
            setup        => sub { $started = time },
            complete     => sub {
                my $row = last_row('update_site_data_api');
                ok( $row, '1行ある' );
                is( $row->method, 'PUT', 'メソッド' );
                is( $row->status, 200,   '成功' );
                is( $row->author_name, MT->model('author')->load(1)->name, '呼んだ人' );
                is( $row->blog_id, $blog->id, 'サイト' );
                like( $row->path, qr{^/v7/sites/1/dataApi}, 'パス' );
                is( json( $row->params )->{enabled}, 'true', '送った値' );
                ok( defined $row->duration_ms, 'かかった時間' );
                # 時刻は UTC（audit => 1 に任せると行ごとに時差が違う）
                my $ts = MtbPro::Audit::utc_ts($started);
                ok( $row->created_on ge $ts && $row->created_on le MtbPro::Audit::utc_ts( time + 1 ), 'created_on は UTC' );
            },
        },
        {   note         => '失敗も記録する（ステータスとエラー文）',
            path         => '/v7/sites/:site_id/entries/999999',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { entry => { title => 'x' } },
            code         => 404,
            complete     => sub {
                my $row = last_row('update_entry');
                is( $row->status, 404, '404' );
                like( $row->error_message, qr/not found/i, 'エラー文' );
            },
        },
        {   note         => '秘密は伏せ、長い値は切り詰める',
            path         => '/v7/sites/:site_id/entries',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            params       => { entry => { title => 'audit', body => ( 'あ' x 3000 ) }, password => 's3cret', apiToken => 'tok' },
            complete     => sub {
                my $row    = last_row('create_entry');
                my $params = json( $row->params );
                is( $params->{password}, '[redacted]', 'password は伏せる' );
                is( $params->{apiToken}, '[redacted]', 'token も伏せる' );
                unlike( $row->params, qr/s3cret/, '値はどこにも残らない' );
                like( $params->{entry}, qr/\.\.\. \[truncated: \d+ chars, sha256=[0-9a-f]{64}\]$/, '長い値は切り詰めて長さと SHA-256 を添える' );
                like( $row->result_ref, qr/^entry:\d+$/, '作られたリソース' );
            },
        },
        {   note         => 'JSON の値の中のパスワードも伏せる（利用者の作成・一括の取り込み）',
            path         => '/v7/users',
            method       => 'POST',
            is_superuser => 1,
            params       => { user => { name => 'audit_nested', displayName => 'N', email => 'n@example.com', password => 'Plain-Secret-123' } },
            complete     => sub {
                my $row = last_row('create_user');
                unlike( $row->params, qr/Plain-Secret-123/, '入れ子のパスワードが平文で残らない' );
                is( json( json( $row->params )->{user} )->{password}, '[redacted]', '伏せ字になる' );
                is( json( json( $row->params )->{user} )->{name}, 'audit_nested', 'ほかの値は残る' );
            },
        },
        {   note         => '配列の中も、認証のヘッダを本文で送ったものも伏せる',
            path         => '/v7/sites/:site_id/entries',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            params       => { entry => { title => 'arr' }, rows => '[{"name":"a","password":"Row-Secret-1"}]', 'X-MT-Authorization' => 'MTAuth accessToken=abc' },
            complete     => sub {
                my $row = last_row('create_entry');
                unlike( $row->params, qr/Row-Secret-1/, '配列の中のパスワード' );
                unlike( $row->params, qr/accessToken=abc/, 'X-MT-Authorization' );
            },
        },
        {   note         => 'ファイルは名前・大きさ・SHA-256 だけ',
            path         => '/v7/sites/:site_id/assets/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $upload ],
            params       => { path => 'audit', autoRenameIfExists => 1 },
            complete     => sub {
                my $row   = last_row('upload_asset_for_site') || last_row('upload_asset');
                my $files = json( $row->files );
                is( $files->[0]{fileName}, 'photo.txt', '名前' );
                is( $files->[0]{bytes}, 6, '大きさ' );
                is( $files->[0]{sha256}, Digest::SHA::sha256_hex("hello\n"), 'SHA-256' );
                unlike( $row->params, qr/hello/, '中身は残らない' );
            },
        },
        {   note         => '作業の説明（X-MTB-Audit-Note）を日本語のまま残す',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true' },
            request_headers => { X_MTB_AUDIT_NOTE => '%E7%A7%BB%E8%A1%8C%EF%BC%88stg%E2%86%92%E6%9C%AC%E7%95%AA%EF%BC%89' },
            complete     => sub { is( last_row('update_site_data_api')->note, '移行（stg→本番）', '説明' ) },
        },
        {   note         => '読み取りは既定では残さない',
            path         => '/v7/sites/:site_id/entries',
            method       => 'GET',
            site         => $blog,
            is_superuser => 1,
            setup        => sub { $count_before_read = $model->count( { endpoint_id => 'list_entries' } ) },
            complete     => sub { is( $model->count( { endpoint_id => 'list_entries' } ), $count_before_read, '増えない' ) },
        },
        {   note         => 'MtbProAuditReads 1 なら読み取りも残す',
            path         => '/v7/sites/:site_id/entries',
            method       => 'GET',
            site         => $blog,
            is_superuser => 1,
            config       => { MtbProAuditReads => 1 },
            complete     => sub {
                is( $model->count( { endpoint_id => 'list_entries' } ), $count_before_read + 1, '1行増えた' );
                MT->config->MtbProAuditReads(0);
            },
        },
        {   note         => '読む: システム管理者は一覧できる',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { endpoint => 'update_site_data_api' },
            complete     => sub {
                my $res = body_of( $_[1] );
                is( $res->{totalResults}, 2, '2件' );
                like( $res->{items}[0]{createdAt}, qr/Z$/, '時刻は UTC で返す' );
                is( $res->{items}[0]{note}, '移行（stg→本番）', '新しい順' );
            },
        },
        {   note         => '読む: failed=true は成功以外だけ',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { failed => 'true' },
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( $res->{totalResults} >= 1, '1件以上' );
                ok( !( grep { $_->{status} == 200 } @{ $res->{items} } ), '200 は含まない' );
            },
        },
        {   note         => '読む: 監査ログの閲覧の記録は既定で除く（ページがずれるため）',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { limit => 1000 },
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( !( grep { $_->{endpoint} =~ /audit_log/ } @{ $res->{items} } ), '閲覧の記録は出ない' );
                ok( $model->count( { endpoint_id => 'list_audit_logs' } ) >= 1, '記録そのものは残っている' );
            },
        },
        {   note         => '読む: 日付で絞る（時差つき）',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { since => '2000-01-01T09:00:00+09:00', until => '2000-01-02' },
            complete     => sub { is( body_of( $_[1] )->{totalResults}, 0, '昔の範囲には無い' ) },
        },
        {   note         => '読む: 時差の無い日付は DefaultTimezone で読み、日付だけの until はその日の終わりまで',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { since => '2026-10-26', until => '2026-10-26' },
            config       => { DefaultTimezone => 9 },
            complete     => sub {
                is_deeply(
                    body_of( $_[1] )->{range},
                    { since => '2026-10-25T15:00:00Z', until => '2026-10-26T14:59:59Z' },
                    '日本時間の 10/26 まる1日'
                );
            },
        },
        {   note         => '読む: 日付が読めない',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            params       => { since => 'yesterday' },
            code         => 400,
        },
        {   note      => '読む: システム管理者でなければ断る',
            path      => '/v7/auditLogs',
            method    => 'GET',
            author_id => $writer->id,
            code      => 403,
        },
        {   note         => '消す口は無い',
            path         => '/v7/auditLogs/1',
            method       => 'DELETE',
            is_superuser => 1,
            code         => 404,
        },
    ]
);

subtest '保持期間を過ぎたものだけを消す' => sub {
    my $old = $model->new;
    $old->set_values( { endpoint_id => 'purge_old', method => 'POST', status => 200 } );
    $old->created_on( MtbPro::Audit::utc_ts( time - 400 * 86400 ) );
    $old->save or die $old->errstr;
    my $recent = $model->new;
    $recent->set_values( { endpoint_id => 'purge_recent', method => 'POST', status => 200 } );
    $recent->created_on( MtbPro::Audit::utc_ts( time - 10 * 86400 ) );
    $recent->save or die $recent->errstr;

    MT->config->MtbProAuditRetentionDays(0);
    is( MtbPro::Audit::purge(), 0, '0 日なら消さない' );

    MT->config->MtbProAuditRetentionDays(365);
    is( MtbPro::Audit::purge(), 1, '365 日を過ぎた1件だけ' );
    ok( !$model->count( { endpoint_id => 'purge_old' } ),   '古い行は消えた' );
    ok( $model->count( { endpoint_id => 'purge_recent' } ), '新しい行は残った' );
};

subtest '日付の解釈（時差つきは UTC に直す）' => sub {
    is( MtbPro::Audit::utc_iso( MtbPro::Audit::utc_ts( MtbPro::Audit::parse_iso('2026-10-25T09:00:00+09:00') ) ), '2026-10-25T00:00:00Z', '+09:00' );
    is( MtbPro::Audit::utc_iso( MtbPro::Audit::utc_ts( MtbPro::Audit::parse_iso('2026-10-25') ) ), '2026-10-25T00:00:00Z', '日付だけは UTC の 0 時' );
    is( MtbPro::Audit::utc_iso( MtbPro::Audit::utc_ts( MtbPro::Audit::parse_iso('2026-10-25T09:00:00-0500') ) ), '2026-10-25T14:00:00Z', '-0500' );
    is( MtbPro::Audit::utc_iso( MtbPro::Audit::utc_ts( MtbPro::Audit::parse_iso( '2026-10-26', 9 ) ) ), '2026-10-25T15:00:00Z', '時差の無いものは既定の時差で' );
    is( MtbPro::Audit::utc_iso( MtbPro::Audit::utc_ts( MtbPro::Audit::parse_iso( '2026-10-26T00:00:00Z', 9 ) ) ), '2026-10-26T00:00:00Z', 'Z は既定の時差に左右されない' );
    ok( !defined MtbPro::Audit::parse_iso('2026-13-40'), '存在しない日付' );
};

done_testing;
