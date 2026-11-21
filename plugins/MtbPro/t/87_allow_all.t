#!/usr/bin/perl
# MtbProAllowAll（mt-config.cgi か MT_CONFIG_MTBPROALLOWALL）: MtbPro のすべてを許可する（主に AI でのテスト用）。
# 管理画面で閉じたエンドポイント・OFF のスイッチ・ユーザーの絞りより優先する。無ければ既定は安全側（閉じている）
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
use MtbProTest qw(body_of);
use MtbPro::Policy;

$test_env->prepare_fixture('db_data');

my $plugin = MT->component('MtbPro');
my $blog   = MT->model('blog')->load(1);
my $other  = MT::Test::Permission->make_author( name => 'other', nickname => 'other' );

# いちばん閉じた状態: 運用時で何もチェックしていない・スイッチは OFF・名簿には他の人だけ
$plugin->save_config( { restricted => 1, all_users => 0, allowed_users => 'nobody-here' }, 'system' );

my %sync = (
    path   => '/v7/objects/sync',
    method => 'POST',
    params => { objects => '[]', since => '20260331000000' },
);

test_data_api(
    [   {   %sync,
            note  => 'MtbProAllowAll が無ければ閉じている',
            code  => 403,
            error => qr/turned off in the MtbPro plugin settings/,
        },
        {   %sync,
            note     => 'MtbProAllowAll 1 なら、閉じたエンドポイント・OFF のスイッチ・名簿をすべて越えて使える',
            config   => { MtbProAllowAll => 1 },
            complete => sub { is( body_of( $_[1] )->{totalResults}, 0, '動いた' ) },
        },
        {   note     => 'ファイルの書き込みのスイッチも開く',
            path     => '/v7/sites/:site_id/files',
            method   => 'DELETE',
            site     => $blog,
            params   => { path => '/no-such-file.js' },
            config   => { MtbProAllowAll => 1 },
            code     => 404,    # スイッチと名簿を通り、ファイルが無いので 404
        },
        {   note     => 'endpointPolicy は allowAll と、スイッチが allowAll で開いていることを返す',
            path     => '/v7/endpointPolicy',
            method   => 'GET',
            config   => { MtbProAllowAll => 1 },
            complete => sub {
                my $res = body_of( $_[1] );
                ok( $res->{allowAll},      'allowAll' );
                ok( $res->{youAreAllowed}, '名簿に無くても使える' );
                ok( !grep( { !$_->{allowed} } @{ $res->{items} } ), '全エンドポイントが許可' );
                is_deeply( [ map { $_->{forcedBy} } @{ $res->{switches} } ], [ 'allowAll', 'allowAll' ], 'スイッチは allowAll で開いている' );
            },
        },
        {   %sync,
            note   => '0 なら効かない（安全側に戻る）',
            config => { MtbProAllowAll => 0 },
            code   => 403,
        },
    ],
    { is_superuser => 1, author_id => $other->id }
);

# 設定画面: 有効なら、画面の設定が効かないことを知らせる
MT->config->MtbProAllowAll(1);
like( MtbPro::Policy::config_template( $plugin, {}, 'system' ), qr/MtbProAllowAll is on/, '画面で知らせる' );
MT->config->MtbProAllowAll(undef);
unlike( MtbPro::Policy::config_template( $plugin, {}, 'system' ), qr/MtbProAllowAll is on/, '無ければ出さない' );

done_testing;
