package MtbPro::DataAPI::Author;

# 記事・ウェブページの作成者を変える Data API エンドポイント。
#
# 標準の Data API には作成者を指定する項目が無く、記事は必ず認証している
# ユーザーの名義になる（entry の author は読み取り専用）。管理画面では
# 「すべての記事の編集」を持つユーザーが作成者を選び直せるので、その条件を
# そのまま API に持ち込む。保存・コールバック・再構築は本体の update と
# 同じ経路（save_object と build_post_save_sub）を通す。

use strict;
use warnings;

use MT::Author;
use MT::Log;
use MT::DataAPI::Endpoint::Common;
use MT::DataAPI::Endpoint::v1::Entry;

my %KIND = (
    entry => {
        label => 'entry',
        a     => 'an entry',
        # 管理画面で作成者の選択ダイアログを開ける権限（blog.edit_all_posts）
        can_change => 'edit_all_posts',
        # 新しい作成者が、そのサイトで記事を書ける権限（blog.create_post）
        can_own => 'create_new_entry',
    },
    page => {
        label      => 'page',
        a          => 'a page',
        can_change => 'edit_all_pages',
        can_own    => 'create_new_page',
    },
);

sub update_entry_author { _update_author( 'entry', @_ ) }
sub update_page_author  { _update_author( 'page',  @_ ) }

sub _update_author {
    my ( $type, $app, $endpoint ) = @_;
    my $kind = $KIND{$type};

    my ( $blog, $orig ) = context_objects( $app, $endpoint )
        or return;

    my $user = $app->user;
    my $perms = $user->permissions( $blog->id );
    return $app->error(
        "Do not have permission to change the author of $kind->{a}.",
        403 )
        unless $user->is_superuser
        || ( $perms && $perms->can_do( $kind->{can_change} ) );

    my $author = _target_author($app) or return;

    unless ( $author->is_superuser ) {
        my $author_perms = $author->permissions( $blog->id );
        return $app->error(
            sprintf(
                "User '%s' cannot be the author: no permission to create %s on this site.",
                $author->name, $kind->{a}
            ),
            400
        ) unless $author_perms && $author_perms->can_do( $kind->{can_own} );
    }

    # 変わらないなら保存しない（更新日時と再構築を無駄に動かさない）。
    return $orig if $orig->author_id == $author->id;

    my $new = $orig->clone;
    $new->author_id( $author->id );

    my $old_name = $orig->author ? $orig->author->name : '';

    # author はリクエスト単位のキャッシュ（クラス:ID がキー）に載っていて、
    # 元の記事と複製で共有している。build_post_save_sub が元の記事で公開
    # ファイルのパスを計算するときに古い作成者を載せ直すので、使う直前ごとに
    # 消す。残すと、再構築で書き出すページにも応答にも前の作成者が出る。
    my $forget = sub { _forget_cached( $new, 'author', 'modified_author' ) };

    my $post_save
        = MT::DataAPI::Endpoint::v1::Entry::build_post_save_sub( $app, $blog,
        $new, $orig );

    $forget->();
    save_object(
        $app, $type, $new, $orig,
        sub {
            $new->modified_by( $user->id );
            $_[0]->();
        }
    ) or return;

    $forget->();
    $post_save->();
    $forget->();

    $app->log(
        {   message => sprintf(
                "Author of %s '%s' (ID: %s) changed from '%s' to '%s' by '%s'",
                $kind->{label}, $new->title, $new->id,
                $old_name, $author->name, $user->name
            ),
            level    => MT::Log::INFO(),
            class    => $type,
            category => 'edit',
            blog_id  => $blog->id,
        }
    );

    $new;
}

# MT::Object::clear_cache は使えない。cache_property が書くのは
# MT->request->cache('object_cache') なのに、clear_cache が消しに行くのは
# MT->request('object_cache')（stash の方）で、置き場所が食い違っている
# （MT 9.0.9 で確認）。キャッシュの置き場所を直接消す。
sub _forget_cached {
    my ( $obj, @keys ) = @_;
    my $oc = MT->request->cache('object_cache') or return;
    my $slot = $oc->{ ref($obj) . ':' . $obj->id } or return;
    delete @{$slot}{@keys};
}

# authorId（数値）か authorName（サインイン名）のどちらかで指定する。
# 名前で指定できるのは、別の環境へ移すときに ID が一致しないため。
sub _target_author {
    my ($app) = @_;
    my $id   = $app->param('authorId');
    my $name = $app->param('authorName');

    return $app->error( "Either authorId or authorName is required.", 400 )
        if ( !defined $id || $id eq '' ) && ( !defined $name || $name eq '' );
    return $app->error( "Give either authorId or authorName, not both.", 400 )
        if defined $id && $id ne '' && defined $name && $name ne '';
    return $app->error( "authorId must be a number.", 400 )
        if defined $id && $id ne '' && $id !~ /\A\d+\z/;

    my $author = MT::Author->load(
        {   ( defined $id && $id ne '' ? ( id => $id ) : ( name => $name ) ),
            type => MT::Author::AUTHOR(),
        }
    );
    return $app->error( "User not found.", 404 ) unless $author;
    return $app->error(
        sprintf( "User '%s' is not active.", $author->name ), 400 )
        unless $author->status == MT::Author::ACTIVE();

    $author;
}

1;
