#!/usr/bin/perl
# 監査ログを書き込みで落とさせない（2026-12 のレビューの D-M2・L3）。
#   - 送り手が決められる値（User-Agent・X-MTB-Audit-Note・パラメータ）を直してから入れる
#   - それでも落ちたら最小限の行で入れ直す
#   - 最小限の行も書けなければ、危ない段（MtbProAuditRequiredGroups）は 500 で断る
#   - 読み取りでも、利用者の書き出しと利用者の管理の設定は必ず残す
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

use MT::Test::DataAPI;
use MtbProTest qw(body_of open_endpoints);

$test_env->prepare_fixture('db_data');
open_endpoints();

use MtbPro::Audit;
use MtbPro::AuditLog;

my $blog  = MT->model('blog')->load(1);
my $model = MT->model('mtbpro_audit');

# 書き込みの失敗を作る。first: 最初の（全部の項目の）行だけ落とす。all: どの行も落とす
our $FAIL = '';
{
    no warnings qw(redefine once);
    my $orig = MtbPro::AuditLog->can('save');
    *MtbPro::AuditLog::save = sub {
        my $self = shift;
        my $minimal = ( $self->note || '' ) =~ /\Aaudit write failed/;
        return $self->error('simulated failure') if $FAIL eq 'all' || ( $FAIL eq 'first' && !$minimal );
        $self->$orig(@_);
    };
}

sub last_row { $model->load( { endpoint_id => $_[0] }, { sort => 'id', direction => 'descend', limit => 1 } ) }

my ( $count_before, $data_api_before );
my $long_ua = ( 'A' x 300 ) . "\xF0\x9F\x98\x80" . "\xFF\xFE";    # バイトのまま。4バイト文字と不正な UTF-8

test_data_api(
    [   {   note            => 'User-Agent: 4バイトの文字と不正な UTF-8 を U+FFFD にし、255 文字で切る',
            path            => '/v7/sites/:site_id/dataApi',
            method          => 'PUT',
            site            => $blog,
            is_superuser    => 1,
            params          => { enabled => 'true' },
            request_headers => { User_Agent => "\xF0\x9F\x98\x80" . "\xC3" . ( 'B' x 300 ) },
            complete        => sub {
                my $row = last_row('update_site_data_api');
                is( $row->status, 200, '操作は通り、結果も書けた' );
                my $ua = $row->user_agent;
                ok( length $ua <= 255, '255 文字以内' );
                like( $ua, qr/\A\x{FFFD}/, '4バイトの文字は U+FFFD' );
                unlike( $ua, qr/[^\x{0000}-\x{FFFF}]/, '4バイトの文字は残らない' );
            },
        },
        {   note            => 'X-MTB-Audit-Note: パーセントエンコードの中の4バイト文字・不正な UTF-8・長すぎる説明',
            path            => '/v7/sites/:site_id/dataApi',
            method          => 'PUT',
            site            => $blog,
            is_superuser    => 1,
            params          => { enabled => 'true' },
            request_headers => { X_MTB_AUDIT_NOTE => '%E7%A7%BB%F0%9F%98%80%FF%00' . ( '%E3%81%82' x 300 ) },
            complete        => sub {
                my $row = last_row('update_site_data_api');
                is( $row->status, 200, '書けた' );
                like( $row->note, qr/\A移\x{FFFD}\x{FFFD}あ/, '4バイトの文字と不正なバイトは U+FFFD、NUL は消す' );
                is( length $row->note, 255, '255 文字で切る' );
            },
        },
        {   note         => 'パラメータの4バイトの文字で落ちない（接続が utf8mb4 なら残し、そうでなければ U+FFFD）',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true', memo => "絵文字\x{1F600}" },
            complete     => sub {
                my $row = last_row('update_site_data_api');
                is( $row->status, 200, '書けた' );
                ok( !defined $row->note || $row->note !~ /audit write failed/, '最小限の行ではない' );
                like( MT::Util::from_json( $row->params )->{memo}, qr/\A絵文字(?:\x{1F600}|\x{FFFD})\z/, '値' );
            },
        },
        {   note         => '全部の項目で書けなければ、最小限の行（だれが・どれを・いつ・失敗の理由）を書く',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true' },
            setup        => sub { $FAIL = 'first' },
            complete     => sub {
                $FAIL = '';
                my $row = last_row('update_site_data_api');
                like( $row->note, qr/\Aaudit write failed: .*simulated failure/, '失敗の理由' );
                is( $row->method, 'PUT', 'メソッド' );
                ok( $row->author_id, '呼んだ人' );
                ok( $row->created_on, '時刻' );
                is( $row->status, 200, '結果は書き足せる（操作は通った）' );
                ok( !defined $row->params, 'パラメータは入れていない' );
            },
        },
        {   note         => 'どの行も書けなければ、危ない段（access）は 500 で断る',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'false' },
            setup        => sub {
                $FAIL = 'all';
                $count_before = $model->count( { endpoint_id => 'update_site_data_api' } );
                $data_api_before = MT->model('blog')->load( $blog->id )->allow_data_api;
            },
            code     => 500,
            error    => qr/audit log could not be written/,
            complete => sub {
                $FAIL = '';
                is( $model->count( { endpoint_id => 'update_site_data_api' } ), $count_before, '行は無い' );
                MT->model('blog')->clear_cache if MT->model('blog')->can('clear_cache');
                is( MT->model('blog')->load( $blog->id )->allow_data_api, $data_api_before, '設定は変わっていない' );
            },
        },
        {   note         => 'どの行も書けなくても、MtbProAuditRequiredGroups none なら止めない',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true' },
            config       => { MtbProAuditRequiredGroups => 'none' },
            setup        => sub { $FAIL = 'all' },
            complete     => sub { $FAIL = ''; MT->config->MtbProAuditRequiredGroups('files,access,migration') },
        },
        {   note         => 'どの行も書けなくても、危なくない段（read）は止めない',
            path         => '/v7/sites/:site_id/blockEditor/blocks',
            method       => 'GET',
            site         => $blog,
            is_superuser => 1,
            config       => { MtbProAuditReads => 1 },
            setup        => sub { $FAIL = 'all' },
            complete     => sub { $FAIL = ''; MT->config->MtbProAuditReads(0) },
        },
        {   note         => 'どの行も書けなくても、本体のエンドポイントは止めない（関所を通らない）',
            path         => '/v7/sites/:site_id/entries',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            params       => { entry => { title => 'no audit' } },
            setup        => sub { $FAIL = 'all' },
            complete     => sub { $FAIL = '' },
        },
        {   note         => '読み取りでも、利用者の管理の設定（get_directory）は残す（MtbProAuditReads 0）',
            path         => '/v7/directory',
            method       => 'GET',
            is_superuser => 1,
            setup        => sub { $count_before = $model->count( { endpoint_id => 'get_directory' } ) },
            complete     => sub { is( $model->count( { endpoint_id => 'get_directory' } ), $count_before + 1, '1行増えた' ) },
        },
        {   note         => '読み取りでも、利用者の書き出し（export_users_bulk）は残す（MtbProAuditReads 0）',
            path         => '/v7/users/bulk',
            method       => 'GET',
            is_superuser => 1,
            setup        => sub { $count_before = $model->count( { endpoint_id => 'export_users_bulk' } ) },
            complete     => sub { is( $model->count( { endpoint_id => 'export_users_bulk' } ), $count_before + 1, '1行増えた' ) },
        },
    ]
);

subtest '_clean' => sub {
    is( MtbPro::Audit::_clean( "a\x{1F600}b", undef, 1 ), "a\x{FFFD}b", '4バイトの文字' );
    is( MtbPro::Audit::_clean( "a\x{1F600}b", undef, 0 ), "a\x{1F600}b", 'utf8mb4 なら残す' );
    is( MtbPro::Audit::_clean( "a\xFFb", undef, 1 ), "a\x{FFFD}b", '不正な UTF-8' );
    is( MtbPro::Audit::_clean( "a\x00\x07b\n", undef, 1 ), "ab\n", '制御文字は消し、改行は残す' );
    is( length MtbPro::Audit::_clean( 'x' x 300, 255, 1 ), 255, '長さ' );
    ok( !defined MtbPro::Audit::_clean( undef, 10, 1 ), 'undef' );
};

subtest 'MT のバックアップに監査ログを入れない' => sub {
    my $inst = MT->registry('backup_instructions') || {};
    ok( $inst->{mtbpro_audit} && $inst->{mtbpro_audit}{skip}, 'skip' );
};

done_testing;
