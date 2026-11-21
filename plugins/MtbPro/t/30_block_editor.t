#!/usr/bin/perl
# ブロックエディタのカスタムブロック。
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

plan skip_all => 'MTBlockEditor が入っていない' unless MT->model('be_block');

my $designer = user_with( 'mtbpro_designer', $blog->id, qw(edit_templates) );
my $nobody   = user_with( 'mtbpro_nobody',   $blog->id );
my $system   = MT->model('blog')->new;
$system->id(0);

my $created;

test_data_api(
    [   {   note      => '作る（管理画面の既定どおり div で包む）',
            path      => '/v7/sites/:site_id/blockEditor/blocks',
            method    => 'POST',
            site      => $blog,
            author_id => $designer->id,
            params    => { block => { identifier => 'mtbpro_note', label => '注意書き', html => '<p>本文</p>', class_name => 'note' } },
            complete  => sub {
                my $res = body_of( $_[1] );
                $created = MT->model('be_block')->load( $res->{id} );
                ok( $created, '保存された' );
                is( $res->{identifier}, 'mtbpro_note', 'identifier' );
                ok( $res->{wrap_root_block}, 'wrap_root_block の既定は真' );
                ok( $res->{can_remove_block}, 'can_remove_block の既定は真' );
            },
        },
        {   note      => '一覧',
            path      => '/v7/sites/:site_id/blockEditor/blocks',
            method    => 'GET',
            site      => $blog,
            author_id => $designer->id,
            complete  => sub {
                my $res = body_of( $_[1] );
                is( $res->{totalResults}, 1, '1件' );
                is( $res->{items}[0]{label}, '注意書き', 'ラベル' );
            },
        },
        {   note      => '書いた項目だけを変える',
            path      => '/v7/sites/:site_id/blockEditor/blocks/:block_id',
            method    => 'PUT',
            site      => $blog,
            setup     => sub { $_[0]{block} = $created },
            author_id => $designer->id,
            params    => { block => { label => '注意' } },
            complete  => sub {
                my $res = body_of( $_[1] );
                is( $res->{label}, '注意', 'ラベルが変わった' );
                is( $res->{html}, '<p>本文</p>', '書かなかった html はそのまま' );
                is( $res->{class_name}, 'note', '書かなかった class_name もそのまま' );
            },
        },
        {   note      => '項目名の綴り違いは 400（黙って捨てない）',
            path      => '/v7/sites/:site_id/blockEditor/blocks/:block_id',
            method    => 'PUT',
            site      => $blog,
            setup     => sub { $_[0]{block} = $created },
            author_id => $designer->id,
            params    => { block => { lable => 'x' } },
            code      => 400,
            error     => qr/Unknown block fields: lable/,
        },
        {   note         => '全体共通（サイト 0）に同じ identifier は置けない',
            path         => '/v7/sites/:site_id/blockEditor/blocks',
            method       => 'POST',
            site         => $system,
            is_superuser => 1,
            params       => { block => { identifier => 'mtbpro_note', label => 'x' } },
            code         => 409,
        },
        {   note      => 'identifier にハイフンは使えない（Invalid value ではなく理由と候補を返す）',
            path      => '/v7/sites/:site_id/blockEditor/blocks',
            method    => 'POST',
            site      => $blog,
            author_id => $designer->id,
            params    => { block => { identifier => 'tmp-banner', label => 'x' } },
            code      => 400,
            error     => qr/Invalid "identifier": tmp-banner\..*no hyphens.*tmp_banner/,
        },
        {   note      => 'ラベルは要る',
            path      => '/v7/sites/:site_id/blockEditor/blocks',
            method    => 'POST',
            site      => $blog,
            author_id => $designer->id,
            params    => { block => { identifier => 'no_label' } },
            code      => 400,
            error     => qr/"label" is required/,
        },
        {   note      => '権限が無い',
            path      => '/v7/sites/:site_id/blockEditor/blocks',
            method    => 'GET',
            site      => $blog,
            author_id => $nobody->id,
            code      => 403,
        },
        {   note      => '消す',
            path      => '/v7/sites/:site_id/blockEditor/blocks/:block_id',
            method    => 'DELETE',
            site      => $blog,
            setup     => sub { $_[0]{block} = $created },
            author_id => $designer->id,
            complete  => sub { ok( !MT->model('be_block')->load( $created->id ), '消えた' ) },
        },
        {   note      => '消したものは 404',
            path      => '/v7/sites/:site_id/blockEditor/blocks/:block_id',
            method    => 'GET',
            site      => $blog,
            setup     => sub { $_[0]{block} = $created },
            author_id => $designer->id,
            code      => 404,
        },
    ]
);

done_testing;
