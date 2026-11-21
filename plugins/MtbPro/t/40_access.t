#!/usr/bin/perl
# Webサービスパスワードの発行と、サイトの Data API の許可。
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

my $writer = user_with( 'mtbpro_writer', $blog->id, qw(create_post) );
my $other  = user_with( 'mtbpro_other',  $blog->id, qw(create_post) );
my $system = MT->model('blog')->new;
$system->id(0);

test_data_api(
    [   {   note      => '自分の分を発行する（me）',
            path      => '/v7/users/me/apiPassword/issue',
            method    => 'POST',
            author_id => $writer->id,
            complete  => sub {
                my $res = body_of( $_[1] );
                ok( length( $res->{apiPassword} || '' ) >= 20, 'パスワードが返る' );
                is( $res->{userId}, $writer->id, '自分の ID' );
                # MT は Webサービスパスワードをハッシュにして持つ（平文では残らない）
                ok( MT->model('author')->load( $writer->id )->is_valid_api_password( $res->{apiPassword} ), '保存された（その値で通る）' );
                unlike( last_log_message(), qr/\Q$res->{apiPassword}\E/, 'ログにパスワードを残さない' );
            },
        },
        {   note      => '他人の分は断る',
            path      => '/v7/users/:user_id/apiPassword/issue',
            method    => 'POST',
            user_id   => $other->id,
            setup     => sub { $_[0]{user} = $other },
            author_id => $writer->id,
            code      => 403,
        },
        {   note         => 'システム管理者は他人の分を発行できる（前の値は使えなくなる）',
            path         => '/v7/users/:user_id/apiPassword/issue',
            method       => 'POST',
            setup        => sub { $_[0]{user} = $other },
            is_superuser => 1,
            complete     => sub {
                my ( $data, $body ) = @_;
                my $first = body_of($body)->{apiPassword};
                ok( MT->model('author')->load( $other->id )->is_valid_api_password($first), '新しい値で通る' );
                $data->{first} = $first;
            },
        },
        {   note         => 'もう一度発行すると、前の値は通らなくなる',
            path         => '/v7/users/:user_id/apiPassword/issue',
            method       => 'POST',
            setup        => sub { $_[0]{user} = $other; $_[0]{before} = MT->model('author')->load( $other->id )->api_password },
            is_superuser => 1,
            complete     => sub {
                my ( $data, $body ) = @_;
                my $author = MT->model('author')->load( $other->id );
                ok( $author->is_valid_api_password( body_of($body)->{apiPassword} ), '新しい値で通る' );
                isnt( $author->api_password, $data->{before}, '保存された値が入れ替わった' );
            },
        },
        {   note         => '居ないユーザー',
            path         => '/v7/users/99999/apiPassword/issue',
            method       => 'POST',
            is_superuser => 1,
            code         => 404,
        },
        {   note         => 'Data API を禁止する',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'false' },
            complete     => sub {
                ok( !body_of( $_[1] )->{enabled}, '応答は false' );
                ok( !MT->model('blog')->load( $blog->id )->allow_data_api, '保存された' );
            },
        },
        {   note         => '読む',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'GET',
            site         => $blog,
            is_superuser => 1,
            complete     => sub { ok( !body_of( $_[1] )->{enabled}, 'false のまま' ) },
        },
        {   note         => '許可に戻す',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'true' },
            complete     => sub { ok( MT->model('blog')->load( $blog->id )->allow_data_api, '許可された' ) },
        },
        {   note         => 'enabled が読めない',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { enabled => 'maybe' },
            code         => 400,
        },
        {   note         => 'システム（サイト 0）は扱わない',
            path         => '/v7/sites/:site_id/dataApi',
            method       => 'GET',
            site         => $system,
            is_superuser => 1,
            code         => 404,
        },
        {   note      => 'システム管理者でなければ断る',
            path      => '/v7/sites/:site_id/dataApi',
            method    => 'GET',
            site      => $blog,
            author_id => $writer->id,
            code      => 403,
        },
    ]
);

done_testing;
