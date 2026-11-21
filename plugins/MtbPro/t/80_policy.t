#!/usr/bin/perl
# どのエンドポイントを開けておくか（プラグインの設定。MtbPro::Policy）。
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
use MtbProTest qw(user_with body_of);
use MtbPro::Policy;

$test_env->prepare_fixture('db_data');

my $blog   = MT->model('blog')->load(1);
my $writer = user_with( 'mtbpro_policy_writer', $blog->id, qw(create_post) );
my $plugin = MT->component('MtbPro');

# 管理画面の保存と同じ形で設定する（チェックが1つなら文字列、複数なら配列、0 なら来ない）
sub set_policy {
    my (%param) = @_;
    $plugin->save_config( \%param, 'system' );
}

sub allowed_map {
    my ($res) = @_;
    +{ map { $_->{id} => ( $_->{allowed} ? 1 : 0 ) } @{ $res->{items} } };
}

my $closed = qr/turned off in the MtbPro plugin settings/;

# ---- 登録: 全エンドポイントが関所を通り、どれかの段に入っている ----
{
    my @endpoints = @{ $plugin->registry( 'applications', 'data_api', 'endpoints' ) || [] };
    for my $ep (@endpoints) {
        is( $ep->{handler}, '$MtbPro::MtbPro::Policy::run', "$ep->{id} は Policy::run を通る" );
        ok( MT->handler_to_coderef( $ep->{mtbpro_handler} ), "$ep->{id} の本来のハンドラがある" );
        ok( MtbPro::Policy::group_of( $ep->{id} ) || $MtbPro::Policy::ALWAYS{ $ep->{id} },
            "$ep->{id} はどれかの段（か、常に開いているもの）に入っている" );
    }
    my %registered = map { $_->{id} => 1 } @endpoints;
    for my $g (@MtbPro::Policy::GROUPS) {
        ok( $registered{$_}, "段 $g->{id} の $_ は登録されている" ) for @{ $g->{endpoints} };
    }
}

test_data_api(
    [   {   note         => '既定はすべて許可（構築時）',
            path         => '/v7/endpointPolicy',
            method       => 'GET',
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( !$res->{restricted}, '絞っていない' );
                my $map = allowed_map($res);
                is( scalar( grep { !$_ } values %$map ), 0, '全部が許可' );
                is( $res->{totalResults}, 25, '25 本' );
                is( scalar @{ $res->{groups} }, 5, '5 段' );
            },
        },
        {   note         => '既定では危ないものも呼べる',
            path         => '/v7/users/me/apiPassword/issue',
            method       => 'POST',
            author_id    => $writer->id,
            code         => 200,
        },
        {   note   => '運用時: 読み取りの1本だけ許可（チェック1つは文字列で来る）',
            setup  => sub { set_policy( restricted => 1, allowed_endpoints => 'get_site_data_api' ) },
            path   => '/v7/sites/:site_id/dataApi',
            method => 'GET',
            is_superuser => 1,
            site   => $blog,
            code   => 200,
        },
        {   note         => '閉じたものは 403 で、どこで開けるかを言う',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            is_superuser => 1,
            site         => $blog,
            params       => { enabled => 'true' },
            code         => 403,
            complete     => sub { like( body_of( $_[1] )->{error}{message}, $closed, '理由と開け方' ) },
        },
        {   note      => '閉じたものは権限があっても断る（Webサービスパスワード）',
            path      => '/v7/users/me/apiPassword/issue',
            method    => 'POST',
            author_id => $writer->id,
            code      => 403,
            complete  => sub {
                like( body_of( $_[1] )->{error}{message}, qr/issue_api_password/, 'どのエンドポイントかを言う' );
                my $log = MT->model('mtbpro_audit')->load( { endpoint_id => 'issue_api_password' }, { sort => 'id', direction => 'descend', limit => 1 } );
                is( $log->status, 403, '断った呼び出しも監査ログに残る' );
            },
        },
        {   note         => '監査ログは閉じられない',
            path         => '/v7/auditLogs',
            method       => 'GET',
            is_superuser => 1,
            code         => 200,
        },
        {   note      => 'どれが開いているかは、一般の利用者も読める',
            path      => '/v7/endpointPolicy',
            method    => 'GET',
            author_id => $writer->id,
            complete  => sub {
                my $res = body_of( $_[1] );
                ok( $res->{restricted}, '絞っている' );
                my $map = allowed_map($res);
                is( $map->{get_site_data_api},  1, '許可したもの' );
                is( $map->{update_site_data_api}, 0, '許可していないもの' );
                is( $map->{list_audit_logs},    1, '監査ログは常に開いている' );
                is( $map->{get_endpoint_policy}, 1, 'この口も常に開いている' );
            },
        },
        {   note   => '複数のチェック（配列）',
            setup  => sub { set_policy( restricted => 1, allowed_endpoints => [qw(get_site_data_api update_site_data_api)] ) },
            path   => '/v7/sites/:site_id/dataApi',
            method => 'PUT',
            is_superuser => 1,
            site   => $blog,
            params => { enabled => 'true' },
            code   => 200,
        },
        {   note         => '運用時で何もチェックしていなければ、常に開いているもの以外は全部閉じる',
            setup        => sub { set_policy( restricted => 1 ) },
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'GET',
            is_superuser => 1,
            site         => $blog,
            code         => 403,
        },
        {   note         => '構築時に戻すと、チェックに関係なく全部開く',
            setup        => sub { set_policy( restricted => 0 ) },
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            is_superuser => 1,
            site         => $blog,
            params       => { enabled => 'true' },
            code         => 200,
        },
        {   note         => '閉じても、その先の権限の検査はそのまま（開いていても一般の利用者は断られる）',
            setup        => sub { set_policy( restricted => 1, allowed_endpoints => 'update_site_data_api' ) },
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            author_id    => $writer->id,
            site         => $blog,
            params       => { enabled => 'true' },
            code         => 403,
            complete     => sub { unlike( body_of( $_[1] )->{error}{message}, $closed, '設定ではなく権限で断っている' ) },
        },
    ]
);

# ---- 設定画面 ----
{
    set_policy( restricted => 1, allowed_endpoints => [qw(get_directory update_entry_author)] );
    my $html = $plugin->config_template( {}, 'system' );
    for my $g (@MtbPro::Policy::GROUPS) {
        like( $html, qr/name="allowed_endpoints" value="$_"/, "$_ のチェックボックスがある" ) for @{ $g->{endpoints} };
    }
    unlike( $html, qr/value="list_audit_logs"/, '常に開いているものは選ばせない' );
    like( $html, qr/id="mtbpro-restricted-1" name="restricted" value="1" onchange="mtbproToggle\(\)" checked/, '運用時が選ばれている' );
    like( $html, qr/<div id="mtbpro-endpoints">/, '運用時は一覧を見せる' );
    like( $html, qr/value="get_directory" data-recommended="1" checked/, '保存したものにチェック' );
    like( $html, qr/value="issue_api_password" data-recommended="0">/, '保存していないものはチェックなし' );

    # 一度も保存していなければ、おすすめ（読み取りとコンテンツ）にチェックが付いた状態で出す
    my $pdata = $plugin->get_config_obj('system');
    $pdata->remove if $pdata->id;
    MT->request( 'plugin_config.' . $plugin->id, undef );
    $html = $plugin->config_template( {}, 'system' );
    like( $html, qr/id="mtbpro-restricted-0" name="restricted" value="0" onchange="mtbproToggle\(\)" checked/, '既定は構築時' );
    like( $html, qr/<div id="mtbpro-endpoints" style="display:none">/, '構築時は一覧を隠す' );
    like( $html, qr/value="update_entry_author" data-recommended="1" checked/, 'おすすめにはチェック' );
    like( $html, qr/value="import_users_bulk" data-recommended="0">/, '危ないものはチェックなし' );
}

done_testing;
