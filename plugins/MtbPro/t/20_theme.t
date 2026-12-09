#!/usr/bin/perl
# テーマにファイルを置く口と、テーマ書き出しの設定。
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

my $nobody = user_with( 'mtbpro_nobody', $blog->id );

my $yaml = $test_env->save_file( 'upload/theme.yaml', "id: mtbpro-test\nname: mtbpro test\nlabel: mtbpro test\nversion: 1.0\nclass: website\n" );
my $tmpl = $test_env->save_file( 'upload/main_index.mtml', "<mt:WebsiteName>\n" );
my $php  = $test_env->save_file( 'upload/evil.php', "<?php echo 1;" );
my $dot  = $test_env->save_file( 'upload/.htaccess', "deny" );

my %on = ( MtbProAllowFileUpload => 1 );

sub theme_dir {
    require MT::Theme;
    my $theme = MT::Theme->load('mtbpro-test') or return;
    $theme->path;
}

test_data_api(
    [   {   note         => '設定で有効にしていなければ断る',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $yaml ],
            config       => { MtbProAllowFileUpload => 0 },
            code         => 403,
            error        => qr/File upload is disabled/,
        },
        {   note         => 'システム管理者でなければ断る',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            author_id    => $nobody->id,
            is_superuser => 0,
            upload       => [ file => $yaml ],
            config       => \%on,
            code         => 403,
            error        => qr/system administrator/,
        },
        {   note         => 'theme.yaml を置くとテーマとして見える',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $yaml ],
            config       => \%on,
            complete     => sub {
                my ( $data, $body ) = @_;
                my $res = body_of($body);
                is( $res->{fileName}, 'theme.yaml', 'ファイル名' );
                ok( !$res->{overwritten}, '新しく置いた' );
                ok( theme_dir(), 'テーマとして読める' );
            },
        },
        {   note         => '下の階層に置く（path）',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $tmpl ],
            params       => { path => 'templates' },
            config       => \%on,
            complete     => sub {
                ok( -f File::Spec->catfile( theme_dir(), 'templates', 'main_index.mtml' ), 'templates/ の下にある' );
            },
        },
        {   note         => '既定では上書きする',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $yaml ],
            config       => \%on,
            complete     => sub { ok( body_of( $_[1] )->{overwritten}, '上書きした' ) },
        },
        {   note         => 'overwrite=0 なら 409',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $yaml ],
            params       => { overwrite => 0 },
            config       => \%on,
            code         => 409,
        },
        {   note         => '.. で外へ出られない',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $tmpl ],
            params       => { path => '../escape' },
            config       => \%on,
            code         => 400,
            error        => qr/Invalid path/,
        },
        {   note         => '実行できる種類は断る',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $php ],
            config       => \%on,
            code         => 400,
            error        => qr/not allowed/,
        },
        {   note         => '. で始まるファイルは断る',
            path         => '/v7/themes/mtbpro-test/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $dot ],
            config       => \%on,
            code         => 400,
        },
        {   note         => 'テーマ ID が不正',
            path         => '/v7/themes/bad~id/files/upload',
            method       => 'POST',
            is_superuser => 1,
            upload       => [ file => $yaml ],
            config       => \%on,
            code         => 400,
        },
        {   note         => '書き出し設定: 静的ファイルのフォルダを入れる',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { staticDirectories => '["css","js"]' },
            complete     => sub {
                my ( $data, $body ) = @_;
                is_deeply( body_of($body)->{staticDirectories}, [qw(css js)], '応答' );
                my $saved = MT->model('blog')->load( $blog->id )->theme_export_settings;
                is( $saved->{blog_static_files}{static_directories}[0], "css\njs", 'MT の保存形式（改行区切りの1つの文字列）' );
            },
        },
        {   note         => '書き出し設定: 読む（エクスポーターの一覧つき）',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'GET',
            site         => $blog,
            is_superuser => 1,
            complete     => sub {
                my $res = body_of( $_[1] );
                is_deeply( $res->{staticDirectories}, [qw(css js)], '入れたフォルダ' );
                ok( ( grep { $_->{id} eq 'blog_static_files' } @{ $res->{exporters} } ), 'エクスポーターの一覧に静的ファイルがある' );
            },
        },
        {   note         => '書き出し設定: フォルダ名が不正',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { staticDirectories => '["../x"]' },
            code         => 400,
        },
        {   note         => '書き出し設定: 知らないエクスポーター',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { settings => '{"nope":{}}' },
            code         => 400,
            error        => qr/Unknown exporter/,
        },
        {   note         => '書き出し設定: settings で ID を入れる（文字列の配列で保存）',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'PUT',
            site         => $blog,
            is_superuser => 1,
            params       => { settings => '{"template_set":{"template_set_export_ids":["1",2]},"core":{"theme_name":"x"}}' },
            complete     => sub {
                my $saved = MT->model('blog')->load( $blog->id )->theme_export_settings;
                is_deeply( $saved->{template_set}{template_set_export_ids}, [ 1, 2 ], 'ID の配列' );
                is_deeply( $saved->{core}{theme_name}, ['x'], '1つの値は配列にする' );
                is( $saved->{blog_static_files}{static_directories}[0], "css\njs", '書かなかったエクスポーターは残る' );
            },
        },
        # 値は本体の書き出しで load({ id => ... }) の条件にそのまま使われる。ハッシュが通ると op が SQL に連結される
        (   map {
                my ( $note, $settings, $error ) = @$_;
                +{  note         => "書き出し設定: 断る: $note",
                    path         => '/v7/sites/:site_id/themeExportSettings',
                    method       => 'PUT',
                    site         => $blog,
                    is_superuser => 1,
                    params       => { settings => $settings },
                    code         => 400,
                    error        => $error,
                    complete     => sub {
                        my $saved = MT->model('blog')->load( $blog->id )->theme_export_settings;
                        is_deeply( $saved->{template_set}{template_set_export_ids}, [ 1, 2 ], '保存された値は変わらない' );
                    },
                };
            } (
                [ '値がハッシュ（SQL の差し込み）', '{"template_set":{"template_set_export_ids":{"op":"= 1 OR 1=1 --","value":"x"}}}', qr/must be a string or an array of strings/ ],
                [ '配列の中のハッシュ', '{"template_set":{"template_set_export_ids":[{"op":"=","value":"1"}]}}', qr/must be a string or an array of strings/ ],
                [ '入れ子の配列', '{"template_set":{"template_set_export_ids":[["1"]]}}', qr/must be a string or an array of strings/ ],
                [ 'null', '{"template_set":{"template_set_export_ids":[null]}}', qr/must be a string or an array of strings/ ],
                [ '数字でない ID', '{"template_set":{"template_set_export_ids":["1 OR 1=1"]}}', qr/must be numeric IDs/ ],
                [ '知らないパラメータ', '{"template_set":{"template_set_export_ids":["1"],"evil":"x"}}', qr/Unknown parameter for template_set: evil/ ],
                [ 'core の知らないパラメータ', '{"core":{"evil":"x"}}', qr/Unknown parameter for core: evil/ ],
                [ '1つでも断れば、ほかの正しいものも入れない', '{"template_set":{"template_set_export_ids":["3"]},"core":{"evil":"x"}}', qr/Unknown parameter/ ],
            )
        ),
        {   note         => '書き出し設定: 権限が無い',
            path         => '/v7/sites/:site_id/themeExportSettings',
            method       => 'GET',
            site         => $blog,
            author_id    => $nobody->id,
            is_superuser => 0,
            code         => 403,
        },
    ]
);

done_testing;
