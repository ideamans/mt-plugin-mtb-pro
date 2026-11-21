#!/usr/bin/perl
# 記事・ウェブページの作成者を変えるエンドポイント。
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
use MtbProTest qw(user_with body_of last_log_message open_endpoints);

$test_env->prepare_fixture('db_data');
open_endpoints();    # 既定は閉じている（安全側）。管理画面で「すべて許可」にしたのと同じにする

my $blog_id = 1;
my $blog    = MT->model('blog')->load($blog_id);

# 呼ぶ人（すべての記事の編集・ウェブページの管理を持つ）と、作成者になれる人・なれない人
my $editor   = user_with( 'mtbpro_editor',   $blog_id, qw(create_post edit_all_posts manage_pages) );
my $writer   = user_with( 'mtbpro_writer',   $blog_id, qw(create_post) );
my $pager    = user_with( 'mtbpro_pager',    $blog_id, qw(manage_pages) );
my $outsider = user_with( 'mtbpro_outsider', $blog_id );

my $entry = MT::Test::Permission->make_entry( blog_id => $blog_id, author_id => $editor->id, title => 'mtbpro entry' );
my $page  = MT::Test::Permission->make_page( blog_id => $blog_id, author_id => $editor->id, title => 'mtbpro page' );

sub author_of { MT->model( $_[0] )->load( $_[1]->id )->author_id }

test_data_api(
    [   {   note      => '名前で変える',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorName => $writer->name },
            complete  => sub {
                my ( $data, $body ) = @_;
                # 応答の author は、システム管理者でない人には id を含めない（表示名だけ）
                is( body_of($body)->{author}{displayName}, $writer->nickname, '応答の作成者が新しい作成者' );
                is( author_of( 'entry', $entry ), $writer->id, '保存されている' );
                like( last_log_message(), qr/Author of entry .* changed from 'mtbpro_editor' to 'mtbpro_writer'/, 'システムログに残る' )
            },
        },
        {   note      => 'ID で戻す',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorId => $editor->id },
            complete  => sub { is( author_of( 'entry', $entry ), $editor->id, '元に戻った' ) },
        },
        {   note      => '同じ作成者なら保存しない',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorId => $editor->id },
            setup     => sub { $_[0]->{before} = MT->model('entry')->load( $entry->id )->modified_on },
            complete  => sub {
                my ($data) = @_;
                is( MT->model('entry')->load( $entry->id )->modified_on, $data->{before}, '更新日時が動かない' );
            },
        },
        {   note      => 'どちらも無い',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => {},
            code      => 400,
            error     => qr/Either authorId or authorName is required/,
        },
        {   note      => '両方ある',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorId => $writer->id, authorName => $writer->name },
            code      => 400,
            error     => qr/not both/,
        },
        {   note      => 'ID が数字でない',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorId => 'abc' },
            code      => 400,
        },
        {   note      => '居ないユーザー',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorName => 'nobody-here' },
            code      => 404,
        },
        {   note      => '新しい作成者にそのサイトの権限が無い',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorName => $outsider->name },
            code      => 400,
            error     => qr/cannot be the author/,
            complete  => sub { is( author_of( 'entry', $entry ), $editor->id, '変わっていない' ) },
        },
        {   note      => '新しい作成者が無効',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $editor->id,
            params    => { authorName => $writer->name },
            setup     => sub { $writer->status( MT::Author::INACTIVE() ); $writer->save },
            code      => 400,
            error     => qr/is not active/,
            complete  => sub { $writer->status( MT::Author::ACTIVE() ); $writer->save },
        },
        {   note      => '呼ぶ人に「すべての記事の編集」が無い（自分の記事でも不可）',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $entry,
            author_id => $writer->id,
            params    => { authorId => $writer->id },
            code      => 403,
            error     => qr/change the author of an entry/,
        },
        {   note      => 'ウェブページの ID を記事の経路で',
            path      => '/v7/sites/:site_id/entries/:entry_id/author',
            method    => 'PUT',
            site      => $blog,
            entry     => $page,
            author_id => $editor->id,
            params    => { authorId => $writer->id },
            code      => 404,
        },
        {   note      => 'ウェブページ: 記事しか書けない人は作成者になれない',
            path      => '/v7/sites/:site_id/pages/:page_id/author',
            method    => 'PUT',
            site      => $blog,
            page      => $page,
            author_id => $editor->id,
            params    => { authorName => $writer->name },
            code      => 400,
            error     => qr/cannot be the author/,
        },
        {   note      => 'ウェブページ: ページを管理できる人へ',
            path      => '/v7/sites/:site_id/pages/:page_id/author',
            method    => 'PUT',
            site      => $blog,
            page      => $page,
            author_id => $editor->id,
            params    => { authorName => $pager->name },
            complete  => sub {
                my ( $data, $body ) = @_;
                is( body_of($body)->{author}{displayName}, $pager->nickname, '応答の作成者' );
                is( author_of( 'page', $page ), $pager->id, '保存されている' );
            },
        },
        {   note      => 'ウェブページ: 呼ぶ人に「ウェブページの管理」が無い',
            path      => '/v7/sites/:site_id/pages/:page_id/author',
            method    => 'PUT',
            site      => $blog,
            page      => $page,
            author_id => $writer->id,
            params    => { authorId => $editor->id },
            code      => 403,
        },
    ]
);

done_testing;
