#!/usr/bin/perl
# endpointPolicy を「いま何が使えるか」のカタログとして読めること（0.7.0）。
#   - version（入っている MtbPro の版）と、呼んだ人（you）
#   - 各エンドポイントの usable（すべての条件を合わせて、いま呼べるか）・blockedBy（断られる理由）・requires（前提）
#   - **usable: false と言ったものは、実際に呼ぶと断られる**（状態ごとに全部叩いて確かめる。前提の表
#     %MtbPro::Policy::REQUIRES とハンドラの require_* がずれたら、ここで落ちる）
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
use MT::Test::Permission;
use MtbProTest qw(user_with body_of open_endpoints);
use MtbPro::Policy;

$test_env->prepare_fixture('db_data');

my $plugin = MT->component('MtbPro');
my $blog   = MT->model('blog')->load(1);
my $writer = user_with( 'mtbpro_catalog_writer', $blog->id, qw(create_post edit_all_posts) );
# 一般の利用者の確認は、サイトの Data API を先に許可してから（無効だと本体が先に中身の無い 403 を返す）
$blog->allow_data_api(1);
$blog->save or die $blog->errstr;
my @endpoints = @{ $plugin->registry( 'applications', 'data_api', 'endpoints' ) || [] };
my %route     = map { $_->{id} => $_ } @endpoints;

# ---- 前提の表は、登録されている全エンドポイントを過不足なく持つ ----
is_deeply( [ sort keys %MtbPro::Policy::REQUIRES ], [ sort keys %route ], '前提の表（REQUIRES）は全エンドポイントを持つ' );

my %REFUSAL = (
    setting    => [ 403, qr/turned off in the MtbPro plugin settings/ ],
    user       => [ 403, qr/limited to the users listed/ ],
    superuser  => [ 403, qr/Only a system administrator/ ],
    switch     => [ 403, qr/is disabled/ ],
    enterprise => [ 409, qr/needs Enterprise\.pack/ ],
    ldap       => [ 409, qr/ExternalUserManagement/ ],
    env        => [ 403, qr/MTBPRO_ENABLE_API_PASSWORD_ISSUE=1/ ],
);

sub items_of { +{ map { $_->{id} => $_ } @{ $_[0]{items} } } }

# 1つの状態で endpointPolicy を読み、確かめ、usable: false のものを全部叩いて断られることを見る
sub check_state {
    my (%a) = @_;
    my $res;
    my %who = $a{superuser} ? ( is_superuser => 1 ) : ( author_id => $writer->id );
    test_data_api(
        [   {   note     => "$a{name}: endpointPolicy を読む",
                path     => '/v7/endpointPolicy',
                method   => 'GET',
                %who,
                ( $a{config} ? ( config => $a{config} ) : () ),
                complete => sub { $res = body_of( $_[1] ) },
            },
        ]
    );
    my $items = items_of($res);
    $a{check}->( $res, $items );

    my @calls;
    for my $it ( grep { !$_->{usable} } values %$items ) {
        my $ep = $route{ $it->{id} };
        ( my $path = $ep->{route} ) =~ s/:site_id/1/g;
        $path =~ s/:theme_id/classic_website/g;
        $path =~ s/:\w+_id/1/g;
        # 最初の理由で断られる（関所 → ハンドラの require_* の順）。文面まで見る（本体の別の 403 と取り違えない）
        my ( $code, $error ) = @{ $REFUSAL{ ( $it->{blockedBy}[0] =~ s/:.*//r ) } };
        push @calls, {
            note   => "$a{name}: usable: false の $it->{id}（" . join( ',', @{ $it->{blockedBy} } ) . "）は断られる",
            path   => "/v7$path",
            method => uc( $ep->{verb} || 'GET' ),
            %who,
            ( $a{config} ? ( config => $a{config} ) : () ),
            code  => $code,
            error => $error,
        };
    }
    test_data_api( \@calls ) if @calls;
    $res;
}

# ---- 既定（入れただけ。閉じている） ----
check_state(
    name      => '既定',
    superuser => 1,
    check     => sub {
        my ( $res, $it ) = @_;
        is( $res->{version}, $plugin->version, 'version は入っている MtbPro の版' );
        ok( $res->{you}{superuser}, '呼んだ人はシステム管理者' );
        ok( !$res->{enterprise}, 'テストの MT に Enterprise.pack は無い' );
        ok( $it->{get_endpoint_policy}{usable}, 'endpointPolicy は使える' );
        ok( $it->{list_audit_logs}{usable},     '監査ログはシステム管理者なら使える' );
        is_deeply( $it->{get_site_data_api}{blockedBy}, ['setting'], '閉じているものは setting' );
        is_deeply( $it->{upload_site_file}{blockedBy}, [ 'setting', 'switch:file_upload' ], '理由はすべて挙げる' );
        is( $res->{usableCount}, 3, '使えるのは常に開いている3本だけ' );
        is( $res->{totalResults}, 25, '25 本' );
    },
);

# ---- すべて許可（構築時）・スイッチは OFF・システム管理者 ----
open_endpoints();
check_state(
    name      => '構築時',
    superuser => 1,
    check     => sub {
        my ( $res, $it ) = @_;
        ok( $it->{get_site_data_api}{usable}, '開いていればシステム管理者は使える' );
        is_deeply( $it->{get_site_data_api}{blockedBy}, [], '理由は空' );
        is_deeply( $it->{upload_site_file}{blockedBy}, ['switch:file_upload'], 'ファイルの書き込みのスイッチ' );
        is_deeply( $it->{restore_asset_file}{blockedBy}, [ 'switch:object_sync', 'switch:file_upload' ], 'スイッチ2つ' );
        is_deeply( $it->{import_users_bulk}{blockedBy}, ['enterprise'], 'Enterprise.pack が要る' );
        is_deeply( $it->{synchronize_directory}{blockedBy}, [ 'enterprise', 'ldap' ], 'Enterprise.pack と LDAP' );
        ok( $it->{update_entry_author}{usable}, 'サイトの権限はシステム管理者なら満たす' );
        is_deeply( $it->{issue_api_password}{blockedBy}, ['env:MTBPRO_ENABLE_API_PASSWORD_ISSUE'], 'Webサービスパスワードの発行は環境変数が要る（既定 OFF）' );
        ok( !$res->{apiPasswordIssue}, 'apiPasswordIssue は false' );
        is_deeply( $it->{update_entry_author}{requires}, ['sitePermission'], '前提にサイトの権限' );
    },
);

# ---- 一般の利用者 ----
check_state(
    name  => '一般の利用者',
    check => sub {
        my ( $res, $it ) = @_;
        ok( !$res->{you}{superuser}, '呼んだ人はシステム管理者でない' );
        is( $res->{you}{name}, 'mtbpro_catalog_writer', '呼んだ人の名前' );
        is_deeply( $it->{get_site_data_api}{blockedBy}, ['superuser'], 'システム管理者だけのもの' );
        is_deeply( $it->{list_audit_logs}{blockedBy},   ['superuser'], '監査ログもシステム管理者だけ' );
        is_deeply( $it->{upload_site_file}{blockedBy}, [ 'superuser', 'switch:file_upload' ], '理由はすべて' );
        ok( $it->{update_entry_author}{usable}, 'サイトの権限で決まるものは使える（サイトごとの権限は呼ぶときに見る）' );
        is_deeply( $it->{issue_api_password}{blockedBy}, ['env:MTBPRO_ENABLE_API_PASSWORD_ISSUE'], 'Webサービスパスワードは既定では発行できない' );
    },
);

# ---- 使えるユーザーを絞り、呼んだ人は名簿に無い ----
$plugin->save_config( { restricted => 0, all_users => 0, allowed_users => "nobody-here\n" }, 'system' );
check_state(
    name      => '名簿に無い',
    superuser => 1,
    check     => sub {
        my ( $res, $it ) = @_;
        ok( !$res->{youAreAllowed}, '使えない人' );
        is_deeply( $it->{get_site_data_api}{blockedBy}, ['user'], '名簿に無い' );
        ok( $it->{get_endpoint_policy}{usable}, 'endpointPolicy は使える' );
        ok( $it->{list_audit_logs}{usable},     '監査ログは名簿に関係なく読める' );
    },
);

# ---- Webサービスパスワードの発行を環境変数で開ける ----
open_endpoints();
$ENV{MTBPRO_ENABLE_API_PASSWORD_ISSUE} = '1';
check_state(
    name  => '発行を開けた一般の利用者',
    check => sub {
        my ( $res, $it ) = @_;
        ok( $res->{apiPasswordIssue}, 'apiPasswordIssue は true' );
        ok( $it->{issue_api_password}{usable}, '自分の Webサービスパスワード（相手ごとの条件は呼ぶときに見る）' );
    },
);
delete $ENV{MTBPRO_ENABLE_API_PASSWORD_ISSUE};

# ---- スイッチを mt-config.cgi で ON（test_data_api の config は後のケースにも残るので最後に置く） ----
check_state(
    name      => 'スイッチ ON',
    superuser => 1,
    config    => { MtbProAllowFileUpload => 1, MtbProAllowObjectSync => 1 },
    check     => sub {
        my ( $res, $it ) = @_;
        ok( $it->{upload_site_file}{usable},   'ファイルの書き込みが使える' );
        ok( $it->{restore_asset_file}{usable}, 'アセットのファイルを置ける' );
        ok( $it->{sync_objects}{usable},       '移行が使える' );
    },
);

done_testing;
