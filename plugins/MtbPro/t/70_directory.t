#!/usr/bin/perl
# 外部ディレクトリ（LDAP）と利用者の一括処理。Enterprise.pack（Movable Type Advanced）が要るものは、
# テストの MT（本体の GitHub 版）には Enterprise.pack が無いので、断り方と、どの MT でも動く部分だけを見る。
# Enterprise.pack が要る動き（同期・取り込み）は mt-launcher の MTA で確かめる（mtb-plugin-pro の tests/e2e-mta.sh）。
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
use MtbProTest qw(user_with body_of open_endpoints);

$test_env->prepare_fixture('db_data');
open_endpoints();    # 既定は閉じている（安全側）。管理画面で「すべて許可」にしたのと同じにする

my $blog   = MT->model('blog')->load(1);
my $writer = user_with( 'mtbpro_dir_writer', $blog->id, qw(create_post) );

test_data_api(
    [   {   note         => '設定の診断: Enterprise.pack が無いと分かる',
            path         => '/v7/directory',
            method       => 'GET',
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( !$res->{enterprise}, 'enterprise は偽' );
                is( $res->{authenticationModule}, 'MT', 'MT 認証' );
                ok( !$res->{bulkImportExport}, '一括の取り込み・書き出しは使えない' );
                is( $res->{checks}[0]{id}, 'enterprise_pack', '最初の確認は Enterprise.pack' );
                ok( !$res->{checks}[0]{ok}, '満たしていない' );
                like( $res->{checks}[0]{message}, qr/Movable Type Advanced/, '何が要るかを言う' );
                ok( !$res->{ok}, '全体も満たしていない' );
                ok( $res->{administrators}{total} >= 1, 'システム管理者の数' );
                ok( !exists $res->{ldap}, 'LDAP でなければ LDAP の設定は出さない' );
            },
        },
        {   note      => '設定の診断はシステム管理者だけ',
            path      => '/v7/directory',
            method    => 'GET',
            author_id => $writer->id,
            code      => 403,
        },
        {   note         => '同期: Enterprise.pack が無ければ 409 で理由を言う',
            path         => '/v7/directory/synchronize',
            method       => 'POST',
            is_superuser => 1,
            code         => 409,
            complete     => sub { like( body_of( $_[1] )->{error}{message}, qr/Enterprise\.pack/, '理由' ) },
        },
        {   note         => '一括の取り込み: Enterprise.pack が無ければ 409',
            path         => '/v7/users/bulk',
            method       => 'POST',
            is_superuser => 1,
            params       => { users => '[{"command":"delete","name":"x"}]' },
            code         => 409,
        },
        {   note      => '一括の取り込みはシステム管理者だけ（Enterprise.pack の有無より先に断る）',
            path      => '/v7/users/bulk',
            method    => 'POST',
            author_id => $writer->id,
            params    => { users => '[]' },
            code      => 403,
        },
        {   note         => '書き出し（JSON）: どの MT でも動き、取り込みに戻せる行で返す',
            path         => '/v7/users/bulk',
            method       => 'GET',
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( $res->{totalResults} >= 2, '利用者の数' );
                my ($row) = grep { $_->{name} eq 'mtbpro_dir_writer' } @{ $res->{items} };
                ok( $row, '作った利用者がいる' );
                is( $row->{command}, 'update', 'update の行' );
                is( $row->{newName}, 'mtbpro_dir_writer', '新しい名前は同じ' );
                is( $row->{displayName}, 'mtbpro_dir_writer nick', '表示名' );
                ok( !exists $row->{password}, 'パスワードは出さない' );
            },
        },
        {   note         => '書き出し（CSV）: UTF-8 で、本体の書き出しと同じ見出し',
            path         => '/v7/users/bulk',
            method       => 'GET',
            is_superuser => 1,
            params       => { output => 'csv' },
            complete     => sub {
                my $csv = body_of( $_[1] )->{csv};
                like( $csv, qr/\Acommand,"user name","new user name","display name",email,language\n/, '見出し' );
                like( $csv, qr/^update,mtbpro_dir_writer,mtbpro_dir_writer,"mtbpro_dir_writer nick",/m, '行' );
            },
        },
        {   note         => '書き出しの形式を間違えたら 400',
            path         => '/v7/users/bulk',
            method       => 'GET',
            is_superuser => 1,
            params       => { output => 'xml' },
            code         => 400,
        },
    ]
);

done_testing;
