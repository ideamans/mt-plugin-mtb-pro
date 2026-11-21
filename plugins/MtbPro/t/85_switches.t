#!/usr/bin/perl
# 重要な ON/OFF スイッチ（ファイルの書き込み・移行の書き込み）の2段:
#   mt-config.cgi（か環境変数）に書いてあればそれで固定（インフラの強制。管理画面より優先・管理画面では変えられない）
#   書いていなければプラグインの設定画面で決める（システム管理者の強制。既定 OFF）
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
use MtbPro::Util;
use MtbPro::Policy;

$test_env->prepare_fixture('db_data');
open_endpoints();

my $plugin = MT->component('MtbPro');

# 管理画面の保存と同じ形（チェックが外れていれば来ない）
sub set_switches {
    my (%param) = @_;
    $plugin->save_config( { restricted => 0, all_users => 1, %param }, 'system' );
}
sub unforce { MT->config->$_(undef) for qw(MtbProAllowFileUpload MtbProAllowObjectSync) }

my %sync = (
    path         => '/v7/objects/sync',
    method       => 'POST',
    is_superuser => 1,
    params       => { objects => '[]', since => '20260331000000' },
);

test_data_api(
    [   {   %sync,
            note  => '既定は OFF（mt-config.cgi にも管理画面にも無い）',
            setup => sub { unforce(); set_switches() },
            code  => 403,
            error => qr/Object sync is disabled\. A system administrator can turn it on in the admin screen/,
        },
        {   %sync,
            note     => '管理画面で ON にすれば動く',
            setup    => sub { unforce(); set_switches( allow_object_sync => 1 ) },
            complete => sub { is( body_of( $_[1] )->{totalResults}, 0, '動いた' ) },
        },
        {   %sync,
            note   => 'mt-config.cgi の 0 は管理画面の ON より優先する（インフラの強制）',
            setup  => sub { set_switches( allow_object_sync => 1 ) },
            config => { MtbProAllowObjectSync => 0 },
            code   => 403,
            error  => qr/MtbProAllowObjectSync in mt-config\.cgi \(or the environment\) turns it off/,
        },
        {   %sync,
            note     => 'mt-config.cgi の 1 は管理画面の OFF より優先する',
            setup    => sub { set_switches() },
            config   => { MtbProAllowObjectSync => 1 },
            complete => sub { ok( body_of( $_[1] ), '動いた' ) },
        },
        {   note         => 'ファイルの書き込みも同じ: 管理画面で ON にすれば動く',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => MT->model('blog')->load(1),
            is_superuser => 1,
            params       => { path => '/no-such-file.js' },
            setup        => sub { unforce(); set_switches( allow_file_upload => 1 ) },
            code         => 404,    # スイッチは通り、ファイルが無いので 404
        },
        {   note         => 'ファイルの書き込み: 管理画面で OFF なら断る',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => MT->model('blog')->load(1),
            is_superuser => 1,
            params       => { path => '/no-such-file.js' },
            setup        => sub { unforce(); set_switches() },
            code         => 403,
            error        => qr/File upload is disabled/,
        },
        {   note         => 'endpointPolicy はスイッチの状態とどこで決まっているかを返す',
            path         => '/v7/endpointPolicy',
            method       => 'GET',
            is_superuser => 1,
            setup        => sub { unforce(); set_switches( allow_file_upload => 1 ) },
            config       => { MtbProAllowObjectSync => 0 },
            complete     => sub {
                my $res = body_of( $_[1] );
                my %sw  = map { $_->{id} => $_ } @{ $res->{switches} };
                ok( $res->{fileUpload}, 'fileUpload は ON（管理画面）' );
                ok( !$res->{objectSync}, 'objectSync は OFF（mt-config.cgi）' );
                ok( !defined $sw{file_upload}{forcedBy}, '管理画面で決まっている' );
                is( $sw{object_sync}{forcedBy}, 'config', 'mt-config.cgi で強制されている' );
            },
        },
    ]
);

# 設定画面: 強制されているスイッチは変えられない（disabled）
unforce();
MT->config->MtbProAllowFileUpload(1);
set_switches();
my $html = MtbPro::Policy::config_template( $plugin, {}, 'system' );
like( $html, qr/id="mtbpro-sw-file_upload"[^>]*checked="checked"[^>]*disabled="disabled"/, 'mt-config.cgi で強制されたものは disabled（値は強制の値）' );
like( $html, qr/Fixed by \[_1\]/, '強制されていると書く' );
unlike( $html, qr/id="mtbpro-sw-object_sync"[^>]*disabled/, '強制されていないものは変えられる' );
unlike( $html, qr/type="hidden" name="allow_file_upload"/, 'システム管理者が OFF なら持ち回る値は無い' );

# 強制されているあいだに保存しても、システム管理者の値を消さない（強制は上書きであって消去ではない）
set_switches( allow_object_sync => 1 );
MT->config->MtbProAllowObjectSync(0);
$html = MtbPro::Policy::config_template( $plugin, {}, 'system' );
like( $html, qr/<input type="hidden" name="allow_object_sync" value="1">/, '強制中もシステム管理者の ON を hidden で持ち回る' );
unlike( $html, qr/id="mtbpro-sw-object_sync"[^>]*checked/, '画面のチェックは強制の値（OFF）' );

done_testing;
