package MtbPro::DataAPI::File;

# ファイルの差し替えと、アセットにできないファイルの置き場。
#
# - アセットの差し替え: MT はアセットを上書きできない（同名は 409）。消して
#   上げ直すと ID が変わり、記事やカスタムフィールドからの参照が切れる。
#   ここでは ID・URL・ファイル名を保ったまま中身だけを入れ替える。
# - サイトのファイル: .js や .html は DeniedAssetFileExtensions でアセットに
#   できない。デザインの JS を置く口が無いので、サイトの公開パスの下へ
#   アセットにせずに書く（MtbProAllowFileUpload で有効化・許可リスト方式）。

use strict;
use warnings;

use File::Spec;
use MT::Log;
use MtbPro::Util qw(require_file_upload safe_relative_dir safe_file_name allowed_extension write_upload bool);

sub replace_asset {
    my ( $app, $endpoint ) = @_;
    my $site = $app->blog;
    return $app->error( 'Site not found', 404 ) unless $site && $site->id;

    my $user = $app->user;
    return $app->error( 'Do not have permission to replace an asset.', 403 )
        unless $user->is_superuser || $app->can_do('edit_assets');

    my $asset = MT->model('asset')->load( { id => scalar $app->param('asset_id'), blog_id => $site->id } )
        or return $app->error( 'Asset not found', 404 );
    my $file_path = $asset->file_path;
    return $app->error( 'This asset has no file to replace (it may be a link).', 400 )
        unless defined $file_path && length $file_path && -f $file_path;

    my ( $fh, $info ) = $app->upload_info('file');
    return $app->error( 'A parameter "file" is required.', 400 ) unless $fh;
    my $name = safe_file_name( $app, scalar $app->param('file') ) or return;

    # 拡張子が変わると、URL はそのままなのに中身の種類が変わる（.jpg の URL で
    # PNG を配る）。それは差し替えではなく別のアセットなので断る。
    my ($new_ext) = $name =~ /\.([^.]+)\z/;
    my $old_ext   = $asset->file_ext;
    return $app->error(
        sprintf( "The new file must have the same extension as the asset (.%s, got %s)", $old_ext, $name ), 400 )
        if lc( $new_ext || '' ) ne lc( $old_ext || '' );

    my $fmgr = $site->file_mgr || do { require MT::FileMgr; MT::FileMgr->new('Local') };
    defined( my $bytes = $fmgr->put( $fh, $file_path, 'upload' ) )
        or return $app->error( 'Cannot write the file: ' . $fmgr->errstr, 500 );

    # 古いサムネイルを消し、画像なら寸法を取り直す（キャッシュを持っている）。
    $asset->remove_cached_files;
    if ( $asset->isa('MT::Asset::Image') ) {
        delete $asset->{__image_info};
        $asset->width(undef);
        $asset->height(undef);
        $asset->image_width;
        $asset->image_height;
    }
    if ( $info && $info->{'Content-Type'} ) {
        $asset->mime_type( $info->{'Content-Type'} ) if $asset->can('mime_type');
    }
    $asset->modified_by( $user->id );
    $asset->save or return $app->error( 'Saving asset failed: ' . $asset->errstr, 500 );

    $app->log(
        {   message  => sprintf( "Asset '%s' (ID: %s) replaced by '%s'", $asset->file_name, $asset->id, $user->name ),
            level    => MT::Log::INFO(),
            class    => 'asset',
            category => 'edit',
            blog_id  => $site->id,
        }
    );
    $asset;    # 標準の asset リソースとして返る
}

sub _site_root {
    my ($app) = @_;
    my $site = $app->blog;
    return $app->error( 'Site not found', 404 ) unless $site && $site->id;
    my $root = $site->site_path;
    return $app->error( 'The site has no publishing path.', 400 ) unless defined $root && length $root;
    ( $site, $root );
}

sub _site_url {
    my ( $site, $dirs, $name ) = @_;
    my $url = $site->site_url;
    $url .= '/' unless $url =~ m{/\z};
    $url . join( '', map {"$_/"} @$dirs ) . $name;
}

# そのファイルを持つアセット。サイトのファイルの口で消したり上書きしたり
# すると、アセットの記録（寸法・サイズ）が実物と食い違うか、ファイルの無い
# アセットが残る。アセットには専用の口（差し替え・削除）がある。
sub _owned_by_asset {
    my ( $app, $site, $dest ) = @_;
    my ( undef, undef, $name ) = File::Spec->splitpath($dest);
    my $want = File::Spec->canonpath($dest);
    my @assets = MT->model('asset')->load( { blog_id => $site->id, file_name => $name, class => '*' } );
    for my $asset (@assets) {
        my $path = $asset->file_path;
        next unless defined $path && File::Spec->canonpath($path) eq $want;
        return $app->error(
            sprintf(
                'This file belongs to asset ID %s. Use the asset endpoints instead (replace: mtb sites assets replace %s %s, delete: mtb sites assets delete %s %s).',
                $asset->id, $site->id, $asset->id, $site->id, $asset->id
            ),
            409
        );
    }
    1;
}

sub upload_site_file {
    my ( $app, $endpoint ) = @_;
    require_file_upload($app) or return;
    # リストの代入は要素数が値になるので `or return` では止まらない。
    my ( $site, $root ) = _site_root($app);
    return unless $site;
    my $dirs = safe_relative_dir( $app, scalar $app->param('path') ) or return;

    my $overwrite = bool( scalar $app->param('overwrite') );
    $overwrite = 1 unless defined $overwrite;

    my $result = write_upload(
        $app,
        base      => $root,
        dirs      => $dirs,
        overwrite => $overwrite,
        fmgr      => $site->file_mgr,
        check     => \&allowed_extension,
        guard     => sub { _owned_by_asset( $_[0], $site, $_[1] ) },
    ) or return;

    $app->log(
        {   message  => sprintf( "Site file '%s' uploaded by '%s'", $result->{path}, $app->user->name ),
            level    => MT::Log::INFO(),
            class    => 'blog',
            category => 'edit',
            blog_id  => $site->id,
        }
    );
    +{ siteId => $site->id, url => _site_url( $site, $dirs, $result->{fileName} ), %$result };
}

# path はサイトの公開パスからのファイルの場所（/js/app.js など）。
# MT が書き出したファイル（アーカイブ・インデックス）も消せてしまうので、
# 許可リストの拡張子に限るのは upload と同じ。
sub delete_site_file {
    my ( $app, $endpoint ) = @_;
    require_file_upload($app) or return;
    # リストの代入は要素数が値になるので `or return` では止まらない。
    my ( $site, $root ) = _site_root($app);
    return unless $site;

    my $path = $app->param('path');
    return $app->error( 'A parameter "path" is required.', 400 ) unless defined $path && length $path;
    my $parts = safe_relative_dir( $app, $path ) or return;
    my @parts = @$parts;
    return $app->error( 'A parameter "path" must point to a file.', 400 ) unless @parts;
    my $name = pop @parts;
    my $dest = File::Spec->catfile( $root, @parts, $name );
    # ディレクトリを先に断る。拡張子の判定に回すと「js という種類は許可されて
    # いない」という的外れな文になる（実地テストで /assets/js を指して出た）。
    return $app->error( "A parameter \"path\" points to a directory ($path); only files can be deleted, one at a time.", 400 )
        if -d $dest;
    allowed_extension( $app, $name ) or return;
    _owned_by_asset( $app, $site, $dest ) or return;

    my $fmgr = $site->file_mgr;
    return $app->error( "File not found: $path", 404 ) unless $fmgr->exists($dest) && -f $dest;
    $fmgr->delete($dest) or return $app->error( 'Cannot delete the file: ' . $fmgr->errstr, 500 );

    $app->log(
        {   message  => sprintf( "Site file '%s' deleted by '%s'", $dest, $app->user->name ),
            level    => MT::Log::INFO(),
            class    => 'blog',
            category => 'edit',
            blog_id  => $site->id,
        }
    );
    +{ siteId => $site->id, path => $dest, url => _site_url( $site, \@parts, $name ), deleted => \1 };
}

1;
