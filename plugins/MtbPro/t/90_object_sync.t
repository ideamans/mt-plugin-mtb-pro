#!/usr/bin/perl
# ID を変えずにオブジェクトを書き込む（移行用）: sync_objects と restore_asset_file。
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

use Digest::SHA ();
use File::Path ();
use MT::Util ();
use MT::Test::DataAPI;
use MT::Test::Permission;
use MtbProTest qw(user_with body_of open_endpoints);

$test_env->prepare_fixture('db_data');
open_endpoints();    # 既定は閉じている（安全側）。管理画面で「すべて許可」にしたのと同じにする

my $blog = MT->model('blog')->load(1);
my $site = $test_env->path('site');
mkdir $site;
$blog->site_path($site);
$blog->site_url('http://example.com/site/');
$blog->save or die $blog->errstr;

my $since = '20260331000000';

# カスタムフィールド（field.*）はメタ。テストの MT には CustomFields（Commercial.pack）が無いので、CustomFields と同じ
# install_meta で記事にメタの列を足す。has_column はメタにも真を返すので、列とメタを取り違えると値が消える（0.4.0 の不具合）
MT->model('entry')->install_meta( { column_defs => { 'field.mtbpro_note' => 'vclob', 'field.mtbpro_flag' => 'vchar' } } );
my $with_cf = MT::Test::Permission->make_entry( blog_id => 1, author_id => 1, title => 'with cf', excerpt => '', text_more => '', keywords => '' );
$with_cf->meta( 'field.mtbpro_note', '<form mt:asset-id="1"><a href="/a.jpg">a</a></form>' );
$with_cf->meta( 'field.mtbpro_flag', 'on' );
$with_cf->column( $_, '20200101000000' ) for qw(created_on modified_on);
$with_cf->save or die $with_cf->errstr;
my $cat   = MT::Test::Permission->make_category( blog_id => $blog->id, label => 'news' );
my $writer = user_with( 'mtbpro_sync_writer', $blog->id, qw(create_post edit_all_posts) );

# target で since の前に作られ、その後変わっていない記事
my $old = MT::Test::Permission->make_entry( blog_id => $blog->id, author_id => 1, title => 'old', text => "a\x0bb" );
_set( $old, created_on => '20200101000000', modified_on => '20200101000000' );
# target で since の後に編集された記事
my $edited = MT::Test::Permission->make_entry( blog_id => $blog->id, author_id => 1, title => 'edited here' );
_set( $edited, created_on => '20200101000000', modified_on => '20260501000000' );
# target で since の後に作られた別物（source の新規と同じ ID）
my $other = MT::Test::Permission->make_entry( blog_id => $blog->id, author_id => 1, title => 'made here' );
_set( $other, created_on => '20260601000000', modified_on => '20260601000000' );

sub _set {
    my ( $obj, %v ) = @_;
    $obj->column( $_, $v{$_} ) for keys %v;
    $obj->save or die $obj->errstr;
}

sub entry_src {
    my ( $id, %v ) = @_;
    my $tags = delete $v{tags};
    my $cats = delete $v{categories};
    +{  type   => 'entry',
        id     => $id,
        values => {
            blog_id => $blog->id, author_id => 1, status => 2, title => "entry $id", text => 'body',
            created_on => '20200101000000', modified_on => '20200101000000', authored_on => '20200101000000', %v,
        },
        ( $tags ? ( tags => $tags ) : () ),
        ( $cats ? ( categories => $cats ) : () ),
    };
}

sub objects { MT::Util::to_json( [@_] ) }
my %on = ( MtbProAllowObjectSync => 1 );
my $new_id = 90001;

sub item { body_of( $_[0] )->{items}[0] }

my $png   = "\x89PNG\r\n\x1a\nmtbpro";
my $file  = $test_env->save_file( 'upload/new.png', $png );
my $sum   = Digest::SHA::sha256_hex($png);
my $asset_src = {
    type   => 'image',
    id     => 90002,
    values => {
        blog_id => $blog->id, file_path => '%r/img/new.png', url => '%r/img/new.png', file_name => 'new.png',
        file_ext => 'png', mime_type => 'image/png', label => 'new', created_on => '20260401000000',
        modified_on => '20260401000000',
    },
    file => { sha256 => $sum },
};

test_data_api(
    [   {   note         => '設定が無ければ断る',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects( entry_src($new_id) ), since => $since },
            code         => 403,
            error        => qr/MtbProAllowObjectSync/,
        },
        {   note      => 'システム管理者でなければ断る',
            path      => '/v7/objects/sync',
            method    => 'POST',
            author_id => $writer->id,
            params    => { objects => objects( entry_src($new_id) ), since => $since },
            config    => \%on,
            code      => 403,
        },
        {   note         => 'since が無ければ断る',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects( entry_src($new_id) ) },
            config       => \%on,
            code         => 400,
        },
        {   note         => 'commit なしは書かない（下見）',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects( entry_src($new_id) ), since => $since },
            config       => \%on,
            complete     => sub {
                my $it = item( $_[1] );
                is( $it->{state},  'create', '作る' );
                ok( !$it->{applied}, '書いていない' );
                ok( !MT->model('entry')->load($new_id), '記事は無いまま' );
            },
        },
        {   note         => '無いものはその ID・日時・タグ・カテゴリで作る',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects(
                    entry_src( $new_id, modified_on => '20260402000000', tags => [ 'a', 'b' ], categories => [ { id => $cat->id, primary => 1 } ] )
                ),
                since  => $since,
                commit => 'true',
            },
            config   => \%on,
            complete => sub {
                is( item( $_[1] )->{state}, 'create', '作った' );
                my $e = MT->model('entry')->load($new_id);
                ok( $e, '同じ ID で作った' );
                is( $e->modified_on, '20260402000000', '更新日時はそのまま' );
                is( $e->created_on,  '20200101000000', '作成日時はそのまま' );
                is_deeply( [ sort $e->get_tags ], [ 'a', 'b' ], 'タグ' );
                is( $e->category && $e->category->id, $cat->id, '主カテゴリ' );
            },
        },
        {   note         => '同じものは書かない（何度流しても同じ）',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects(
                    entry_src( $new_id, modified_on => '20260402000000', tags => [ 'b', 'a' ], categories => [ { id => $cat->id, primary => 1 } ] )
                ),
                since  => $since,
                commit => 1,
            },
            config   => \%on,
            complete => sub { is( item( $_[1] )->{state}, 'same', '同じ' ) },
        },
        {   note         => 'target で変わっていないものは違う列だけ書き、更新日時も source のもの',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $old->id, title => 'from source', text => 'ab', modified_on => '20260410000000' ) ),
                since   => $since,
                commit  => 1,
            },
            config   => \%on,
            complete => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'update', '更新' );
                my $e = MT->model('entry')->load( $old->id );
                is( $e->title,       'from source',    '題が変わった' );
                is( $e->modified_on, '20260410000000', '更新日時は source のもの（書いた時刻にならない）' );
                is( $e->text, "a\x0bb", '制御文字が落ちただけの本文は書き戻さない' );
                ok( !grep( { $_ eq 'text' } @{ $it->{diff} } ), '本文は違いに入らない' );
            },
        },
        {   note         => 'カスタムフィールドが同じなら same（列として読んで空と比べない）',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $with_cf->id, title => 'with cf', authored_on => $with_cf->authored_on,
                    status => $with_cf->status, text => $with_cf->text,
                    'field.mtbpro_note' => '<form mt:asset-id="1"><a href="/a.jpg">a</a></form>', 'field.mtbpro_flag' => 'on' ) ),
                since => $since,
            },
            config   => \%on,
            complete => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'same', '同じ' );
                is_deeply( $it->{diff}, [], '違いは無い' );
            },
        },
        {   note         => 'カスタムフィールドの違いはメタとして書き、ほかのフィールドを消さない',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $with_cf->id, title => 'with cf', authored_on => $with_cf->authored_on,
                    status => $with_cf->status, text => $with_cf->text, modified_on => '20260405000000',
                    'field.mtbpro_note' => '<form mt:asset-id="1"><a href="/a.jpg">a</a></form>', 'field.mtbpro_flag' => 'off' ) ),
                since  => $since,
                commit => 1,
            },
            config   => \%on,
            complete => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'update', '更新' );
                is_deeply( [ sort grep { /^field\./ } @{ $it->{diff} } ], ['field.mtbpro_flag'], '違うのは変えたフィールドだけ（重複しない）' );
                my $e = MT->model('entry')->load( $with_cf->id );
                is( $e->meta('field.mtbpro_flag'), 'off', '変えたフィールドが入った' );
                like( $e->meta('field.mtbpro_note'), qr{href="/a\.jpg"}, 'ほかのフィールドは消えていない' );
            },
        },
        {   note         => 'source が持たないカスタムフィールドは空にする（バックアップは空の値を書き出さない）',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $with_cf->id, title => 'with cf', authored_on => $with_cf->authored_on,
                    status => $with_cf->status, text => $with_cf->text, modified_on => '20260406000000',
                    'field.mtbpro_note' => '<form mt:asset-id="1"><a href="/a.jpg">a</a></form>' ) ),
                since  => $since,
                commit => 1,
            },
            config   => \%on,
            complete => sub {
                my $e = MT->model('entry')->load( $with_cf->id );
                ok( !$e->meta('field.mtbpro_flag'), '送らなかったフィールドは空' );
                like( $e->meta('field.mtbpro_note'), qr{href="/a\.jpg"}, '送ったフィールドはそのまま' );
            },
        },
        {   note         => 'この口で書いた後に source がまた変わったら update（自分の書き込みを target の変更と取り違えない）',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $with_cf->id, title => 'with cf again', authored_on => $with_cf->authored_on,
                    status => $with_cf->status, text => $with_cf->text, modified_on => '20260407000000',
                    'field.mtbpro_note' => '<form mt:asset-id="1"><a href="/a.jpg">a</a></form>' ) ),
                since  => $since,
                commit => 1,
            },
            config   => \%on,
            setup    => sub {
                # 書いた後に target で編集されたら、そちらは守る（次のケース）ための前提: いまは書いたままの更新日時
                is( MT->model('entry')->load( $with_cf->id )->modified_on, '20260406000000', '前に書いた更新日時のまま' );
            },
            complete => sub {
                is( item( $_[1] )->{state}, 'update', '更新（bothChanged にしない）' );
                is( MT->model('entry')->load( $with_cf->id )->title, 'with cf again', '書いた' );
            },
        },
        {   note         => 'この口で書いた後に target で編集されたら守る',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $with_cf->id, title => 'source third', modified_on => '20260408000000' ) ),
                since   => $since,
                commit  => 1,
            },
            config   => \%on,
            setup    => sub { _set( MT->model('entry')->load( $with_cf->id ), title => 'edited on target', modified_on => '20260409000000' ) },
            complete => sub {
                is( item( $_[1] )->{state}, 'bothChanged', '両方で変わった' );
                is( MT->model('entry')->load( $with_cf->id )->title, 'edited on target', '守った' );
            },
        },
        {   note         => 'target で since の後に変わったものは書かない',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects( entry_src( $edited->id, title => 'source' ) ), since => $since, commit => 1 },
            config       => \%on,
            complete     => sub {
                my $it = item( $_[1] );
                is( $it->{state},  'targetChanged', 'target で変わった' );
                is( $it->{action}, 'skip',          '飛ばす' );
                is( MT->model('entry')->load( $edited->id )->title, 'edited here', 'そのまま' );
            },
        },
        {   note         => 'force で名指しすれば書く',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $edited->id, title => 'source' ) ),
                since   => $since,
                force   => 'entry:' . $edited->id,
                commit  => 1,
            },
            config   => \%on,
            complete => sub {
                is( item( $_[1] )->{action}, 'update', '書いた' );
                is( MT->model('entry')->load( $edited->id )->title, 'source', '変わった' );
            },
        },
        {   note         => 'target で since の後に作られた別物の ID は、prefer=source でも書かない',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( $other->id, created_on => '20260415000000', modified_on => '20260415000000' ) ),
                since   => $since,
                prefer  => 'source',
                force   => 'entry:' . $other->id,
                commit  => 1,
            },
            config   => \%on,
            complete => sub {
                is( item( $_[1] )->{state}, 'idCollision', 'ID の衝突' );
                is( MT->model('entry')->load( $other->id )->title, 'made here', 'そのまま' );
            },
        },
        {   note         => '無いカテゴリを指す記事は書かない',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( entry_src( 90003, categories => [ { id => 999999, primary => 1 } ] ) ),
                since   => $since,
                commit  => 1,
            },
            config   => \%on,
            complete => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'error', 'エラー' );
                like( $it->{error}, qr/category 999999/, '理由' );
                ok( !MT->model('entry')->load(90003), '作っていない' );
            },
        },
        {   note         => 'アセットを作ると、ファイルが要ると返す',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects($asset_src), since => $since, commit => 1 },
            config       => \%on,
            complete     => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'create', '作った' );
                ok( $it->{fileNeeded}, 'ファイルが要る' );
                is( MT->model('asset')->load( { id => 90002, class => '*' } )->class, 'image', '画像として作った' );
            },
        },
        {   note         => 'ファイルを置くには MtbProAllowFileUpload も要る',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            setup        => sub { $_[0]{asset} = MT->model('asset')->load( { id => 90002, class => '*' } ) },
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => \%on,
            code         => 403,
        },
        {   note         => 'sha256 が合わなければ断る',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            setup        => sub { $_[0]{asset} = MT->model('asset')->load( { id => 90002, class => '*' } ) },
            is_superuser => 1,
            upload       => [ file => $file ],
            params       => { sha256 => 'ff' x 32 },
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
        },
        {   note         => 'ファイルの無いアセットにファイルを置く（記録は変えない）',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            setup        => sub { $_[0]{asset} = MT->model('asset')->load( { id => 90002, class => '*' } ) },
            is_superuser => 1,
            upload       => [ file => $file ],
            params       => { sha256 => $sum },
            config       => { %on, MtbProAllowFileUpload => 1 },
            complete     => sub {
                my $res = body_of( $_[1] );
                ok( $res->{written}, '書いた' );
                ok( -f "$site/img/new.png", 'ファイルがある' );
                is( MT->model('asset')->load( { id => 90002, class => '*' } )->modified_on, '20260401000000', '記録の更新日時はそのまま' );
            },
        },
        {   note         => '置いた後はファイルも同じ',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => { objects => objects($asset_src), since => $since },
            config       => \%on,
            complete     => sub {
                my $it = item( $_[1] );
                is( $it->{state}, 'same', '同じ' );
                is( $it->{file},  'same', 'ファイルも同じ' );
                ok( !$it->{fileNeeded}, 'もう要らない' );
            },
        },
    ]
);

# ---- ファイルの置き場所になる値は、サイトの外・実行形式を断る（任意のファイルを上書きさせない） ----
sub asset_at {
    my ( $id, %v ) = @_;
    +{ type => 'image', id => $id, values => { blog_id => $blog->id, file_name => 'a.jpg', file_ext => 'jpg', url => '%r/a.jpg',
            created_on => '20260401000000', modified_on => '20260401000000', file_path => '%r/a.jpg', %v } };
}
my @bad_paths = (
    [ 'mt-config.cgi を指す絶対パス',             asset_at( 91001, file_path => '/mt/mt-config.cgi' ), qr/must start with %r/ ],
    [ 'サイトの外へ出る ..',                      asset_at( 91002, file_path => '%r/../../mt/plugins/x.jpg' ), qr/must not contain '\.\.'/ ],
    [ 'file_name は jpg でも実際のパスが .cgi',    asset_at( 91003, file_path => '%r/x.cgi' ), qr/not allowed: x\.cgi/ ],
    [ '.htaccess',                                asset_at( 91004, file_path => '%r/.htaccess', file_name => '.htaccess' ), qr/not allowed/ ],
    [ 'テンプレートの出力先がサイトの外',          { type => 'template', id => 91005, values => { blog_id => $blog->id, name => 'x', type => 'index', outfile => '../../x.html', text => 'x' } }, qr/outfile must be relative/ ],
    [ 'テンプレートの出力先が絶対パス',            { type => 'template', id => 91006, values => { blog_id => $blog->id, name => 'y', type => 'index', outfile => '/etc/x.html', text => 'x' } }, qr/outfile must be relative/ ],
    [ 'アーカイブマッピングの出力先に ..',          { type => 'templatemap', id => 91007, values => { blog_id => $blog->id, archive_type => 'Individual', template_id => 1, file_template => '../%f' } }, qr/file_template must be relative/ ],
    [ 'ユーザーは書けない',                        { type => 'author', id => 91008, values => { name => 'x' } }, qr/cannot be synced: author/ ],
    [ 'プラグインの設定は書けない',                { type => 'plugindata', id => 91009, values => { plugin => 'MtbPro' } }, qr/cannot be synced: plugindata/ ],
);
test_data_api(
    [   map {
            my ( $note, $obj, $err ) = @$_;
            +{  note         => "書かない: $note",
                path         => '/v7/objects/sync',
                method       => 'POST',
                is_superuser => 1,
                params       => { objects => objects($obj), since => $since, commit => 1 },
                config       => \%on,
                complete     => sub {
                    my $it = item( $_[1] );
                    is( $it->{state}, 'error', 'エラー' );
                    like( $it->{error}, $err, '理由' );
                    ok( !MT->model( $obj->{type} eq 'image' ? 'asset' : $obj->{type} eq 'author' ? 'author' : $obj->{type} )
                            ->load( $obj->{type} eq 'image' ? { id => $obj->{id}, class => '*' } : $obj->{id} ), '作っていない' )
                        unless $obj->{type} eq 'plugindata';
                },
            }
        } @bad_paths
    ]
);

# ---- ID・値に条件（ハッシュ・配列）を混ぜさせない ----
# ID や値は load() の条件と column() にそのまま渡る。Data::ObjectDriver は { op => ..., value => ... } の op を SQL に
# 連結するので、ハッシュが通ると SQL を差し込める。下見（commit なし）でも断る
my $inject = { op => '= 1 OR 1=1 --', value => 'x' };
my @bad_input = (
    [ 'id がハッシュ',                   { %{ entry_src(91101) }, id => $inject },                                       qr/Unknown id/ ],
    [ 'id が数字でない',                 { %{ entry_src(91102) }, id => '1 OR 1=1' },                                    qr/Unknown id/ ],
    [ 'id が 0 で始まる',                { %{ entry_src(91103) }, id => '0123' },                                        qr/Unknown id/ ],
    [ 'values の値がハッシュ（blog_id）', entry_src( 91104, blog_id => $inject ),                                        qr/values\.blog_id must be a string/ ],
    [ 'values の値が配列（author_id）',   entry_src( 91105, author_id => [1] ),                                            qr/values\.author_id must be a string/ ],
    [ 'categories の id がハッシュ',      entry_src( 91106, categories => [ { id => $inject } ] ),                         qr/categories: invalid id/ ],
    [ 'categories の id が数字でない',    entry_src( 91107, categories => [ { id => '1 OR 1=1' } ] ),                      qr/categories: invalid id/ ],
    [ 'categories が配列でない',          entry_src( 91108, categories => { id => 1 } ),                                   qr/categories must be an array/ ],
    [ 'assets の id がハッシュ',          { %{ entry_src(91109) }, assets => [ { id => $inject } ] },                      qr/assets: invalid id/ ],
    [ 'assets の id が配列',              { %{ entry_src(91110) }, assets => [ { id => [1] } ] },                          qr/assets: invalid id/ ],
    [ 'tags にハッシュ',                  entry_src( 91111, tags => [$inject] ),                                           qr/tags must be an array of strings/ ],
);
test_data_api(
    [   map {
            my ( $note, $obj, $err ) = @$_;
            map {
                my $commit = $_;
                +{  note         => "断る: $note" . ( $commit ? '（書く）' : '（下見）' ),
                    path         => '/v7/objects/sync',
                    method       => 'POST',
                    is_superuser => 1,
                    params       => { objects => objects($obj), since => $since, ( $commit ? ( commit => 1 ) : () ) },
                    config       => \%on,
                    complete     => sub {
                        my $it = item( $_[1] );
                        is( $it->{state}, 'error', 'エラー' );
                        like( $it->{error}, $err, '理由' );
                        ok( !MT->model('entry')->load( { id => [ 91101 .. 91111 ] } ), '作っていない' );
                    },
                }
            } ( 0, 1 )
        } @bad_input
    ]
);

# 出力先に MT のテンプレートタグ（正規表現の \ を含む）を書いたアーカイブマッピングは書ける（実際の移行データにある形）
test_data_api(
    [   {   note         => 'file_template のテンプレートタグ（\ を含む）は断らない',
            path         => '/v7/objects/sync',
            method       => 'POST',
            is_superuser => 1,
            params       => {
                objects => objects( { type => 'templatemap', id => 91010, values => { blog_id => $blog->id, archive_type => 'Category', template_id => 1,
                    file_template => '<mt:If test="$x =~ /^(dog|cat)\/.*$/"><$mt:FileTemplate format="%c/%E.html"$></mt:If>' } } ),
                since => $since,
            },
            config   => \%on,
            complete => sub { is( item( $_[1] )->{state}, 'create', '作る（下見）' ) },
        },
    ]
);

# 本体の経路で作られた、サイトの外を指すアセット（sync を通らない）にもファイルを置かせない
my $outside = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/o.jpg', file_path => $test_env->path('outside') . '/o.jpg',
    file_name => 'o.jpg', file_ext => 'jpg', mime_type => 'image/jpeg',
);
my $cgi_path = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/p.jpg', file_path => "$site/img/p.cgi",
    file_name => 'p.jpg', file_ext => 'jpg', mime_type => 'image/jpeg',
);
my $dot_path = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/q.jpg', file_path => "$site/img/.htaccess",
    file_name => 'q.jpg', file_ext => 'jpg', mime_type => 'image/jpeg',
);
my $double_ext = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/r.jpg', file_path => "$site/img/r.php.jpg",
    file_name => 'r.jpg', file_ext => 'jpg', mime_type => 'image/jpeg',
);
test_data_api(
    [   {   note         => 'restoreFile: サイトの外を指すアセットには置かない',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $outside,
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/outside the site/,
            complete     => sub { ok( !-e $test_env->path('outside') . '/o.jpg', '書いていない' ) },
        },
        {   note         => 'restoreFile: file_name が jpg でも実際のパスが .cgi なら置かない',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $cgi_path,
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/not allowed: p\.cgi/,
            complete     => sub { ok( !-e "$site/img/p.cgi", '書いていない' ) },
        },
        {   note         => 'restoreFile: 実際のパスが . で始まる名前（.htaccess）なら置かない',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $dot_path,
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/not allowed: \.htaccess/,
            complete     => sub { ok( !-e "$site/img/.htaccess", '書いていない' ) },
        },
        {   note         => 'restoreFile: 実際のパスの途中の拡張子が実行できる種類（r.php.jpg）なら置かない',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $double_ext,
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/not allowed: r\.php\.jpg/,
            complete     => sub { ok( !-e "$site/img/r.php.jpg", '書いていない' ) },
        },
    ]
);

# サイトのディレクトリがまだ無いときも、サイトの中なら置く（0.6.0〜0.8.1 はさかのぼった親だけを比べてサイトの外と断っていた）。
# サイトの外は、サイトのディレクトリが無くても断る
my $fresh_root = $test_env->path('fresh') . '/site';
my $fresh_in = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/f.png', file_path => "$fresh_root/img/f.png",
    file_name => 'f.png', file_ext => 'png', mime_type => 'image/png',
);
my $fresh_out = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/g.png', file_path => $test_env->path('fresh') . '/g.png',
    file_name => 'g.png', file_ext => 'png', mime_type => 'image/png',
);
my $fresh_sibling = MT::Test::Permission->make_asset(
    class => 'image', blog_id => $blog->id, url => '%r/h.png', file_path => "${fresh_root}2/h.png",
    file_name => 'h.png', file_ext => 'png', mime_type => 'image/png',
);
my $use_fresh = sub {
    my $b = MT->model('blog')->load( $blog->id );
    $b->site_path($fresh_root);
    $b->save or die $b->errstr;
};
test_data_api(
    [   {   note         => 'restoreFile: サイトのディレクトリがまだ無くても、サイトの中なら置く',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $fresh_in,
            setup        => $use_fresh,
            is_superuser => 1,
            upload       => [ file => $file ],
            params       => { sha256 => $sum },
            config       => { %on, MtbProAllowFileUpload => 1 },
            complete     => sub {
                ok( body_of( $_[1] )->{written}, '書いた' );
                ok( -f "$fresh_root/img/f.png", 'ファイルがある' );
            },
        },
        {   note         => 'restoreFile: サイトのディレクトリが無いとき、その親に置くアセットは断る',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $fresh_out,
            setup        => sub { $use_fresh->(); File::Path::rmtree($fresh_root) },
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/outside the site/,
            complete     => sub { ok( !-e $test_env->path('fresh') . '/g.png', '書いていない' ) },
        },
        {   note         => 'restoreFile: サイトのディレクトリが無いとき、名前が前方一致するだけの隣（site2）は断る',
            path         => '/v7/sites/:site_id/assets/:asset_id/restoreFile',
            method       => 'POST',
            site         => $blog,
            asset        => $fresh_sibling,
            setup        => $use_fresh,
            is_superuser => 1,
            upload       => [ file => $file ],
            config       => { %on, MtbProAllowFileUpload => 1 },
            code         => 400,
            error        => qr/outside the site/,
            complete     => sub { ok( !-e "${fresh_root}2/h.png", '書いていない' ) },
        },
    ]
);

done_testing;
