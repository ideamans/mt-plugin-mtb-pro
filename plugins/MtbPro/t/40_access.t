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

# ユーザーの管理の権限（edit_other_profile）を持つが、システム管理者ではない人
my $manager = MT::Test::Permission->make_author( name => 'mtbpro_manager', nickname => 'mtbpro_manager nick' );
$manager->can_manage_users_groups(1);
$manager->save or die $manager->errstr;
# システム管理者（発行される側）
my $admin = MT::Test::Permission->make_author( name => 'mtbpro_admin', nickname => 'mtbpro_admin nick' );
$admin->is_superuser(1);
$admin->save or die $admin->errstr;
# 無効のユーザー（発行される側）
my $disabled = MT::Test::Permission->make_author( name => 'mtbpro_disabled', nickname => 'mtbpro_disabled nick' );
$disabled->status( MT::Author::INACTIVE() );
$disabled->save or die $disabled->errstr;

my $ENV_NAME = 'MTBPRO_ENABLE_API_PASSWORD_ISSUE';
my $off      = qr/Issuing Web Services Passwords is disabled.*MTBPRO_ENABLE_API_PASSWORD_ISSUE=1/;

# ---- 既定では使えない（環境変数で開けたときだけ）。管理画面で「すべて許可」でも、MtbProAllowAll でも開かない ----
delete $ENV{$ENV_NAME};
test_data_api(
    [   {   note         => '既定: システム管理者が自分の分でも断る',
            path         => '/v7/users/me/apiPassword/issue',
            method       => 'POST',
            is_superuser => 1,
            code         => 403,
            error        => $off,
        },
        {   note      => '既定: 一般の利用者の自分の分も断る（パスワードは変わらない）',
            path      => '/v7/users/me/apiPassword/issue',
            method    => 'POST',
            author_id => $writer->id,
            setup     => sub { $_[0]{before} = MT->model('author')->load( $writer->id )->api_password },
            code      => 403,
            error     => $off,
            complete  => sub { is( MT->model('author')->load( $writer->id )->api_password, $_[0]{before}, '変わっていない' ) },
        },
        {   note         => '1 以外の値（0）では開かない',
            path         => '/v7/users/me/apiPassword/issue',
            method       => 'POST',
            setup        => sub { $ENV{$ENV_NAME} = '0' },
            is_superuser => 1,
            code         => 403,
            error        => $off,
        },
        {   note         => '1 以外の値（true）では開かない',
            path         => '/v7/users/me/apiPassword/issue',
            method       => 'POST',
            setup        => sub { $ENV{$ENV_NAME} = 'true' },
            is_superuser => 1,
            code         => 403,
            error        => $off,
        },
        {   note         => 'endpointPolicy は使えないと言う',
            path         => '/v7/endpointPolicy',
            method       => 'GET',
            setup        => sub { delete $ENV{$ENV_NAME} },
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( !$res->{apiPasswordIssue}, 'apiPasswordIssue は false' );
                my ($it) = grep { $_->{id} eq 'issue_api_password' } @{ $res->{items} };
                ok( !$it->{usable}, 'usable は false' );
                is_deeply( $it->{blockedBy}, ['env:MTBPRO_ENABLE_API_PASSWORD_ISSUE'], '理由は環境変数' );
            },
        },
    ]
);

# ---- 環境変数で開けたとき ----
$ENV{$ENV_NAME} = '1';

test_data_api(
    [   {   note         => '開けると endpointPolicy は使えると言う',
            path         => '/v7/endpointPolicy',
            method       => 'GET',
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( $res->{apiPasswordIssue}, 'apiPasswordIssue は true' );
                my ($it) = grep { $_->{id} eq 'issue_api_password' } @{ $res->{items} };
                ok( $it->{usable}, 'usable は true' );
            },
        },
        {   note      => 'ユーザーの管理の権限があっても、システム管理者の分は断る（なりすましで昇格させない）',
            path      => '/v7/users/:user_id/apiPassword/issue',
            method    => 'POST',
            setup     => sub { $_[0]{user} = $admin; $_[0]{before} = MT->model('author')->load( $admin->id )->api_password },
            author_id => $manager->id,
            code      => 403,
            error     => qr/Only a system administrator can issue a Web Services Password for a system administrator/,
            complete  => sub { is( MT->model('author')->load( $admin->id )->api_password, $_[0]{before}, 'システム管理者のパスワードは変わらない' ) },
        },
        {   note      => 'ユーザーの管理の権限があっても、初期データのシステム管理者（ID 1）の分は断る',
            path      => '/v7/users/:user_id/apiPassword/issue',
            method    => 'POST',
            setup     => sub { $_[0]{user} = MT->model('author')->load(1) },
            author_id => $manager->id,
            code      => 403,
            error     => qr/for a system administrator/,
        },
        {   note      => 'ユーザーの管理の権限があっても、無効のユーザーの分は断る',
            path      => '/v7/users/:user_id/apiPassword/issue',
            method    => 'POST',
            setup     => sub { $_[0]{user} = $disabled },
            author_id => $manager->id,
            code      => 403,
            error     => qr/for a disabled user/,
        },
        {   note      => 'ユーザーの管理の権限があれば、一般の利用者の分は発行できる（管理画面と同じ）',
            path      => '/v7/users/:user_id/apiPassword/issue',
            method    => 'POST',
            setup     => sub { $_[0]{user} = $other },
            author_id => $manager->id,
            complete  => sub {
                my $res = body_of( $_[1] );
                ok( MT->model('author')->load( $other->id )->is_valid_api_password( $res->{apiPassword} ), '新しい値で通る' );
            },
        },
    ]
);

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

# MtbProAllowAll（すべてを許可）でも開かない（config は後のケースにも残るので最後に置く）
delete $ENV{$ENV_NAME};
test_data_api(
    [   {   note         => 'MtbProAllowAll でも開かない',
            path         => '/v7/users/me/apiPassword/issue',
            method       => 'POST',
            is_superuser => 1,
            config       => { MtbProAllowAll => 1 },
            code         => 403,
            error        => $off,
        },
    ]
);

done_testing;
