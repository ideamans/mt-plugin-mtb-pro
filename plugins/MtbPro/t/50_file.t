#!/usr/bin/perl
# アセットの差し替えと、アセットにできないサイトのファイル。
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


use Compress::Zlib ();

# png($w, $h) は w×h の小さな PNG のバイト列。寸法を確かめるためだけのもの。
sub png {
    my ( $w, $h ) = @_;
    my $raw = join '', map { "\0" . ( "\xff\x00\x00" x $w ) } 1 .. $h;
    my $chunk = sub {
        my ( $type, $data ) = @_;
        pack( 'N', length $data ) . $type . $data . pack( 'N', Compress::Zlib::crc32( $type . $data ) );
    };
    "\x89PNG\r\n\x1a\n" . $chunk->( 'IHDR', pack( 'NNCCCCC', $w, $h, 8, 2, 0, 0, 0 ) )
        . $chunk->( 'IDAT', Compress::Zlib::compress($raw) ) . $chunk->( 'IEND', '' );
}

my $site = $test_env->path('site');
mkdir $site;
mkdir "$site/img";
$blog->site_path($site);
$blog->site_url('http://example.com/site/');
$blog->save or die $blog->errstr;

{
    open my $fh, '>:raw', "$site/img/logo.png" or die $!;
    print {$fh} png( 2, 1 );
}
my $asset = MT::Test::Permission->make_asset(
    class     => 'image',
    blog_id   => $blog->id,
    url       => '%r/img/logo.png',
    file_path => "$site/img/logo.png",
    file_name => 'logo.png',
    file_ext  => 'png',
    mime_type => 'image/png',
    label     => 'logo',
);
my $linked = MT::Test::Permission->make_asset(
    blog_id   => $blog->id,
    url       => 'http://example.com/elsewhere.pdf',
    file_path => "$site/no-such-file.pdf",
    file_name => 'elsewhere.pdf',
    file_ext  => 'pdf',
);

my $new_png = $test_env->save_file( 'upload/logo.png', png( 4, 3 ) );
my $as_jpg  = $test_env->save_file( 'upload/logo.jpg', png( 4, 3 ) );
my $js      = $test_env->save_file( 'upload/app.js',   "console.log('mtbpro');\n" );
my $php     = $test_env->save_file( 'upload/x.php',    "<?php echo 1;" );
my $zip     = $test_env->save_file( 'upload/a.zip',    "PK" );
my $php_txt = $test_env->save_file( 'upload/x.php.txt', "<?php echo 1;" );

my $assets_editor = user_with( 'mtbpro_assets', $blog->id, qw(edit_assets) );
my $writer        = user_with( 'mtbpro_writer', $blog->id, qw(create_post) );
my %on            = ( MtbProAllowFileUpload => 1 );

sub slurp { local ( @ARGV, $/ ) = @_; <> }

test_data_api(
    [   {   note      => 'ID と URL を保ったまま中身を差し替える',
            path      => '/v7/sites/:site_id/assets/:asset_id/replace',
            method    => 'POST',
            site      => $blog,
            asset     => $asset,
            author_id => $assets_editor->id,
            upload    => [ file => $new_png ],
            complete  => sub {
                my $res = body_of( $_[1] );
                is( $res->{id}, $asset->id, '同じ ID' );
                like( $res->{url}, qr{/img/logo\.png$}, '同じ URL' );
                is( $res->{meta}{width},  4, '幅を取り直した' );
                is( $res->{meta}{height}, 3, '高さを取り直した' );
                is( slurp("$site/img/logo.png"), png( 4, 3 ), 'ファイルが入れ替わった' );
            },
        },
        {   note      => '拡張子が変わる差し替えは断る',
            path      => '/v7/sites/:site_id/assets/:asset_id/replace',
            method    => 'POST',
            site      => $blog,
            asset     => $asset,
            author_id => $assets_editor->id,
            upload    => [ file => $as_jpg ],
            code      => 400,
            error     => qr/same extension/,
        },
        {   note      => 'ファイルの無いアセットは差し替えられない',
            path      => '/v7/sites/:site_id/assets/:asset_id/replace',
            method    => 'POST',
            site      => $blog,
            asset     => $linked,
            author_id => $assets_editor->id,
            upload    => [ file => $new_png ],
            code      => 400,
        },
        {   note      => 'アセットを編集できない人は断る',
            path      => '/v7/sites/:site_id/assets/:asset_id/replace',
            method    => 'POST',
            site      => $blog,
            asset     => $asset,
            author_id => $writer->id,
            upload    => [ file => $new_png ],
            code      => 403,
        },
        {   note         => 'サイトのファイル: 設定で有効にしていなければ断る',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $js ],
            config       => { MtbProAllowFileUpload => 0 },
            code         => 403,
        },
        {   note         => 'サイトのファイル: .js をアセットにせずに置く',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $js ],
            params       => { path => '/js' },
            config       => \%on,
            complete     => sub {
                my $res = body_of( $_[1] );
                # ブログは親のウェブサイトの URL と組み合わさるので、MT の site_url から作る
                my $base = MT->model('blog')->load( $blog->id )->site_url;
                $base .= '/' unless $base =~ m{/$};
                is( $res->{url}, $base . 'js/app.js', '公開 URL' );
                ok( -f "$site/js/app.js", 'サイトのパスの下にある' );
                ok( !MT->model('asset')->load( { file_name => 'app.js' } ), 'アセットにはならない' );
            },
        },
        {   note         => 'サイトのファイル: overwrite=0 なら 409',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $js ],
            params       => { path => '/js', overwrite => 'false' },
            config       => \%on,
            code         => 409,
        },
        {   note         => 'サイトのファイル: 実行できる種類は断る',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $php ],
            config       => \%on,
            code         => 400,
        },
        {   note         => 'サイトのファイル: 途中の拡張子が実行できる種類なら断る（x.php.txt。txt は許可リストにある）',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $php_txt ],
            config       => \%on,
            code         => 400,
            error        => qr/not allowed: x\.php\.txt/,
            complete     => sub { ok( !-e "$site/x.php.txt", '書いていない' ) },
        },
        {   note         => 'サイトのファイル: 許可リストに無い拡張子は断る',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $zip ],
            config       => \%on,
            code         => 400,
            error        => qr/allowed:/,
        },
        {   note         => 'サイトのファイル: .. で外へ出られない',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $js ],
            params       => { path => '/js/../../etc' },
            config       => \%on,
            code         => 400,
        },
        {   note      => 'サイトのファイル: システム管理者でなければ断る',
            path      => '/v7/sites/:site_id/files/upload',
            method    => 'POST',
            site      => $blog,
            author_id => $writer->id,
            upload    => [ file => $js ],
            config    => \%on,
            code      => 403,
        },
        {   note         => 'サイトのファイル: アセットのファイルは上書きしない（寸法の記録が食い違う）',
            path         => '/v7/sites/:site_id/files/upload',
            method       => 'POST',
            site         => $blog,
            is_superuser => 1,
            upload       => [ file => $new_png ],
            params       => { path => '/img' },
            config       => \%on,
            code         => 409,
            error        => qr/belongs to asset ID \d+.*assets replace/,
        },
        {   note         => 'サイトのファイル: アセットのファイルは消さない（ファイルの無いアセットが残る）',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => $blog,
            is_superuser => 1,
            params       => { path => '/img/logo.png' },
            config       => \%on,
            code         => 409,
            error        => qr/belongs to asset ID \d+.*assets delete/,
            complete     => sub { ok( -f "$site/img/logo.png", '残っている' ) },
        },
        {   note         => 'サイトのファイル: ディレクトリは消さない（拡張子の話にしない）',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => $blog,
            is_superuser => 1,
            params       => { path => '/js' },
            config       => \%on,
            code         => 400,
            error        => qr/points to a directory/,
            complete     => sub { ok( -f "$site/js/app.js", '中身も残っている' ) },
        },
        {   note         => 'サイトのファイル: 消す',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => $blog,
            is_superuser => 1,
            params       => { path => '/js/app.js' },
            config       => \%on,
            complete     => sub { ok( !-e "$site/js/app.js", '消えた' ) },
        },
        {   note         => 'サイトのファイル: 無いものは 404',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => $blog,
            is_superuser => 1,
            params       => { path => '/js/app.js' },
            config       => \%on,
            code         => 404,
        },
        {   note         => 'サイトのファイル: 許可リストに無い拡張子は消せない',
            path         => '/v7/sites/:site_id/files',
            method       => 'DELETE',
            site         => $blog,
            is_superuser => 1,
            params       => { path => '/index.php' },
            config       => \%on,
            code         => 400,
        },
    ]
);

subtest '実行・設定として読まれうる名前（is_executable）' => sub {
    require MtbPro::Util;
    my $x = \&MtbPro::Util::is_executable;
    ok( $x->($_), "断る: $_" ) for qw(
        x.php x.PHP x.php.txt x.php.jpg x.cgi.css x.phtml x.phtm x.php6 x.inc x.inc.txt x.php.
        .htaccess .user.ini .env x.htaccess web.config WEB.CONFIG php.ini user.ini dir/x.php.txt
    );
    ok( !$x->($_), "通す: $_" ) for qw(
        app.js app.min.js vite.config.js tailwind.config.mjs config.json ini.css x.txt logo.png php phpinfo.html
    );
};

done_testing;
