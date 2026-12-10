package MtbPro::Util;

# エンドポイントが共通で使う部品。
#
# このプラグインのエンドポイントには、サーバにファイルを書くもの
# （テーマ・サイトのファイル）がある。Data API は外に公開されていることが
# 多いので、書く系は「システム管理者」「mt-config.cgi で明示的に有効化」
# 「書き込み先を決まったディレクトリの中に閉じる」「実行できる拡張子は
# 常に拒否」の4つで守る。ここにある関数はその4つを1か所に集めたもの。

use strict;
use warnings;

use File::Spec;
use MT::FileMgr;

use base 'Exporter';
our @EXPORT_OK = qw(
    require_superuser require_file_upload require_switch switch_state allow_all
    safe_relative_dir safe_file_name deny_executable is_executable allowed_extension
    write_upload json_param bool
);

# 実行されうる拡張子。サイトの公開ディレクトリやテーマに置くと、
# サーバの設定次第でコードとして動く。許可リストに書かれても通さない。
# **最後の拡張子だけでなく、名前の2つ目以降のどの区切りにあっても断る。** Apache の AddHandler は
# x.php.txt の php にも効く（2026-12 のレビューの L1）。
my %EXECUTABLE = map { $_ => 1 } qw(
    cgi fcgi pl pm plx php php2 php3 php4 php5 php6 php7 php8 phtml phtm pht phar phps inc
    py pyc rb sh bash zsh ksh csh exe com bat cmd so dll dylib jsp jspx
    asp aspx cer shtml shtm stm htaccess htpasswd
);

# サーバの設定として読まれる拡張子。最後の拡張子のときだけ断る（web.config・php.ini・.user.ini）。
# 途中にあっても読まれないので、vite.config.js のような普通の名前は通す。
my %CONFIG_EXT = map { $_ => 1 } qw(ini config);

sub require_superuser {
    my ($app) = @_;
    return 1 if $app->user && $app->user->is_superuser;
    $app->error( 'Only a system administrator can do this.', 403 );
}

# 重要な ON/OFF スイッチは2段で決める（2026-11-21 の方針）:
#   1. インフラが強制する: mt-config.cgi か環境変数（MT_CONFIG_MTBPROALLOWFILEUPLOAD など）に書いてあれば、その値で固定。
#      管理画面では変えられない
#   2. システム管理者が強制する: 書いていなければ、プラグインの設定画面（システム）で決める。既定は OFF
# どちらも Data API からは変えられない（エージェントが自分で開けられないように）。インフラの強制が優先する。
our %SWITCHES = (
    file_upload => {
        directive => 'MtbProAllowFileUpload',
        setting   => 'allow_file_upload',
        label     => 'File upload',
    },
    object_sync => {
        directive => 'MtbProAllowObjectSync',
        setting   => 'allow_object_sync',
        label     => 'Object sync',
    },
);

# MtbProAllowAll（mt-config.cgi か MT_CONFIG_MTBPROALLOWALL）が真なら、MtbPro のすべてを許可する。
# インフラの強制のいちばん上で、個別のスイッチ・管理画面の設定より優先する。主に AI でのテスト用
sub allow_all {
    my $v = MT->config->get('MtbProAllowAll');
    defined $v && $v ne '' && $v ? 1 : 0;
}

# switch_state('file_upload') は { enabled => 0|1, forcedBy => 'allowAll' | 'config' | undef }。
sub switch_state {
    my ($name) = @_;
    my $s = $SWITCHES{$name} or die "unknown switch: $name";
    return { enabled => 1, forcedBy => 'allowAll' } if allow_all();
    my $v = MT->config->get( $s->{directive} );
    return { enabled => ( $v ? 1 : 0 ), forcedBy => 'config' } if defined $v && $v ne '';
    my $p = MT->component('MtbPro');
    my $cfg = $p ? ( $p->get_config_hash('system') || {} ) : {};
    { enabled => ( $cfg->{ $s->{setting} } ? 1 : 0 ), forcedBy => undef };
}

sub require_switch {
    my ( $app, $name ) = @_;
    require_superuser($app) or return;
    my $st = switch_state($name);
    return 1 if $st->{enabled};
    my $s = $SWITCHES{$name};
    $app->error(
        $st->{forcedBy}
        ? "$s->{label} is disabled. $s->{directive} in mt-config.cgi (or the environment) turns it off; that is the server administrator's decision and it cannot be changed in the admin screen."
        : "$s->{label} is disabled. A system administrator can turn it on in the admin screen (System > Plugins > MtbPro > Settings), or the server administrator with \"$s->{directive} 1\" in mt-config.cgi.",
        403
    );
}

# ファイルを書くエンドポイント（テーマ・サイトのファイル・アセットのファイル）。既定では無効。
sub require_file_upload { require_switch( $_[0], 'file_upload' ) }

# path パラメータ（送り先のディレクトリ）を検査して、区切りごとの配列で返す。
# 先頭の / は「起点そのもの」を意味する（アセットの path と同じ書き方）。
sub safe_relative_dir {
    my ( $app, $path ) = @_;
    $path = '' unless defined $path;
    $path =~ s{\\}{/}g;
    $path =~ s{\A/+}{};
    $path =~ s{/+\z}{};
    return [] if $path eq '';
    my @parts = split m{/+}, $path;
    for my $part (@parts) {
        return $app->error( "Invalid path: $path", 400 )
            if $part eq '..' || $part eq '.' || $part =~ /\A\./ || $part !~ /\A[\w\-.@~]+\z/;
    }
    \@parts;
}

sub safe_file_name {
    my ( $app, $name ) = @_;
    # アップロードの param('file') はファイル名として振る舞うハンドルの
    # オブジェクトで、そのまま応答に入れると JSON にできずに 500 になる。
    $name = defined $name ? "$name" : '';
    $name =~ s{.*[/\\]}{};    # ブラウザによってはフルパスが来る
    return $app->error( "Invalid file name: $name", 400 )
        if $name eq '' || $name =~ /\A\./ || $name !~ /\A[\w\-.@~]+\z/;
    $name;
}

sub _ext {
    my ($name) = @_;
    return '' unless $name =~ /\.([^.]+)\z/;
    lc $1;
}

# 名前（パスの最後の部分）が、実行・設定として読まれうるか。
#   - . で始まる名前（.htaccess・.user.ini など。サーバの設定になる）
#   - 2つ目以降の区切りのどれかが %EXECUTABLE（x.php.txt・x.php.）
#   - 最後の区切りが %CONFIG_EXT（web.config・user.ini）
sub is_executable {
    my ($name) = @_;
    $name = defined $name ? "$name" : '';
    $name =~ s{.*[/\\]}{};
    return 1 if $name =~ /\A\./;
    my @parts = map { s/\s+\z//r } split /\./, lc $name, -1;
    shift @parts;    # 先頭は名前そのもの
    return 0 unless @parts;
    return 1 if grep { $EXECUTABLE{$_} } @parts;
    # Windows は末尾の . と空白を無視する（x.config. は x.config）
    ( my $last = lc $name ) =~ s/[.\s]+\z//;
    return 1 if $CONFIG_EXT{ _ext($last) };
    0;
}

sub deny_executable {
    my ( $app, $name ) = @_;
    return $app->error( "This type of file is not allowed: $name", 400 )
        if is_executable($name);
    1;
}

# サイトのファイルは許可リスト方式（MtbProFileExtensions）。
sub allowed_extension {
    my ( $app, $name ) = @_;
    deny_executable( $app, $name ) or return;
    my %allowed = map { lc($_) => 1 } grep {length} split /[\s,]+/,
        ( MT->config->MtbProFileExtensions || '' );
    return 1 if $allowed{ _ext($name) };
    $app->error(
        "This type of file is not allowed: $name (allowed: "
            . join( ', ', sort keys %allowed ) . ')',
        400
    );
}

# アップロードされた file を $base/@$dirs/$name に書き、書いた場所を返す。
# 既にあるファイルは overwrite が真のときだけ上書きする。
sub write_upload {
    my ( $app, %args ) = @_;
    my ( $fh, $info ) = $app->upload_info('file');
    return $app->error( 'A parameter "file" is required.', 400 ) unless $fh;

    my $name = safe_file_name( $app, $args{name} || scalar $app->param('file') ) or return;
    $args{check}->( $app, $name ) or return;

    my $dir  = File::Spec->catdir( $args{base}, @{ $args{dirs} } );
    my $dest = File::Spec->catfile( $dir, $name );
    my $fmgr = $args{fmgr} || MT::FileMgr->new('Local');

    # guard は書く先が決まってから見る（アセットのファイルかどうかなど）。
    if ( $args{guard} ) { $args{guard}->( $app, $dest ) or return; }

    my $existed = $fmgr->exists($dest) ? 1 : 0;
    return $app->error( "A file named '$name' already exists.", 409 )
        if $existed && !$args{overwrite};

    $fmgr->mkpath($dir)
        or return $app->error( "Cannot create directory: " . $fmgr->errstr, 500 )
        unless $fmgr->exists($dir);
    defined( my $bytes = $fmgr->put( $fh, $dest, 'upload' ) )
        or return $app->error( "Cannot write $name: " . $fmgr->errstr, 500 );

    +{ path => $dest, fileName => $name, bytes => $bytes + 0, overwritten => $existed ? \1 : \0 };
}

# entry= のような JSON の本文パラメータを読む。
sub json_param {
    my ( $app, $name ) = @_;
    my $raw = $app->param($name);
    return $app->error( "A parameter \"$name\" is required.", 400 )
        unless defined $raw && $raw ne '';
    my $data = eval { $app->current_format->{unserialize}->($raw) };
    return $app->error( "A parameter \"$name\" is invalid.", 400 )
        unless ref $data eq 'HASH';
    $data;
}

# "1" "true" "0" "false" を真偽にする。分からなければ undef。
sub bool {
    my ($v) = @_;
    return undef unless defined $v;
    return 1 if $v =~ /\A(?:1|true|yes|on)\z/i;
    return 0 if $v =~ /\A(?:0|false|no|off|)\z/i;
    undef;
}

1;
