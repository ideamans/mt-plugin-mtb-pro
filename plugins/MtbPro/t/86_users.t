#!/usr/bin/perl
# 使えるユーザーを絞る（構築者だけに使わせる）。
#   - 絞ったら、名簿に無い人は**どのエンドポイントも**通らない（システム管理者でも）。登録されている全部を叩いて確かめる
#   - 常に開いているもの（監査ログ・endpointPolicy）は絞らない
#   - 照合は ID。ユーザー名を付け替えても名簿の人になりすませない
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
use MtbProTest qw(body_of open_endpoints);
use MtbPro::Policy;

$test_env->prepare_fixture('db_data');
open_endpoints();

my $plugin  = MT->component('MtbPro');
my $blog    = MT->model('blog')->load(1);
my $builder = MT::Test::Permission->make_author( name => 'builder', nickname => 'builder' );
my $other   = MT::Test::Permission->make_author( name => 'other',   nickname => 'other' );
# test_data_api は is_superuser を全ユーザーについて差し替える（ケースか第2引数で指定）。ここでは両方をシステム管理者にする
my %admins = ( is_superuser => 1 );

# 管理画面の保存と同じ経路（save_config → save_config_filter で名前を ID に直す）
sub set_users {
    my (%param) = @_;
    $plugin->save_config( { restricted => 0, %param }, 'system' );
}
my $limited = qr/limited to the users listed in the MtbPro plugin settings/;

test_data_api(
    [   {   note      => '既定は全員に許可（名簿に無い人も使える）',
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $other->id,
            code      => 200,
        },
        {   note      => '絞ったら、名簿の人は使える',
            setup     => sub { set_users( all_users => 0, allowed_users => "builder\n" ) },
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $builder->id,
            code      => 200,
        },
        {   note      => '名簿に無い人はシステム管理者でも断る',
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $other->id,
            code      => 403,
            error     => $limited,
        },
        {   note      => '監査ログは名簿に無いシステム管理者も読める（監督する人を締め出さない）',
            path      => '/v7/auditLogs',
            method    => 'GET',
            author_id => $other->id,
            code      => 200,
        },
        {   note      => 'endpointPolicy は絞っていることと、呼んだ人が使えないことを返す（名簿そのものは出さない）',
            path      => '/v7/endpointPolicy',
            method    => 'GET',
            author_id => $other->id,
            complete  => sub {
                my $res = body_of( $_[1] );
                ok( $res->{usersRestricted}, '絞っている' );
                ok( !$res->{youAreAllowed}, '呼んだ人は使えない' );
                unlike( $_[1], qr/builder/, '名簿の名前は出さない' );
            },
        },
    ],
    \%admins
);

# ---- 登録されている全エンドポイントを、名簿に無いシステム管理者で叩く ----
# Policy::run は本来のハンドラより前に断るので、パスの ID は何でもよい。断られずに本来の処理に入ったら（403 以外・
# 文面が違う）、その口は絞りをすり抜けている。新しく足したエンドポイントも自動で対象になる
{
    my @calls;
    for my $ep ( @{ $plugin->registry( 'applications', 'data_api', 'endpoints' ) || [] } ) {
        next if $MtbPro::Policy::ALWAYS{ $ep->{id} };
        ( my $path = $ep->{route} ) =~ s/:site_id/1/g;
        $path =~ s/:theme_id/classic_website/g;
        $path =~ s/:\w+_id/1/g;
        push @calls,
            {
            note      => "名簿に無い人は $ep->{id} を使えない",
            path      => "/v7$path",
            method    => uc( $ep->{verb} || 'GET' ),
            author_id => $other->id,
            code      => 403,
            error     => $limited,
            };
    }
    ok( scalar @calls >= 20, 'すべてのエンドポイント（常に開いているもの以外）を叩く: ' . scalar @calls . ' 本' );
    test_data_api( \@calls, \%admins );
}

# ---- なりすまし: ユーザー名を付け替えても通らない（照合は ID） ----
test_data_api(
    [   {   note  => '名簿の人の名前を付け替え、別の人がその名前を名乗っても通らない',
            setup => sub {
                $builder->name('builder-renamed');
                $builder->save or die $builder->errstr;
                $other->name('builder');
                $other->save or die $other->errstr;
            },
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $other->id,
            code      => 403,
            error     => $limited,
        },
        {   note      => '名簿の人は名前を変えても使える',
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $builder->id,
            code      => 200,
        },
        {   note      => '見つからない名前しか無ければ誰も通らない',
            setup     => sub { set_users( all_users => 0, allowed_users => "no-such-user" ) },
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $builder->id,
            code      => 403,
            error     => $limited,
        },
        {   note      => '全員に許可に戻せば絞らない',
            setup     => sub { set_users( all_users => 1, allowed_users => "no-such-user" ) },
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $builder->id,
            code      => 200,
        },
    ],
    \%admins
);

# 設定画面: 見つからない名前を知らせる
set_users( all_users => 0, allowed_users => "builder-renamed\nno-such-user" );
my $html = MtbPro::Policy::config_template( $plugin, {}, 'system' );
like( $html, qr/builder-renamed <span class="text-muted">\(ID \d+\)/, '見つかった人は ID を出す' );
like( $html, qr/no-such-user <__trans phrase="\(user not found/, '見つからない人は知らせる' );
like( $html, qr/id="mtbpro-all-users"(?![^>]*checked)/, '全員に許可はオフ' );

done_testing;
