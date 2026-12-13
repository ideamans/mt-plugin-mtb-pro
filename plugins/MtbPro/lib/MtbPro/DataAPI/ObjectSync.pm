package MtbPro::DataAPI::ObjectSync;

# ID を変えずにオブジェクトを書き込む（移行用）。
#
# 別の MT（旧版のバックアップなど）で編集された記事・カテゴリ・アセット・テンプレートを、
# **同じ ID・同じ作成日と更新日・同じ作成者**のまま、この MT に持ち込む。管理画面の取り込み（復元）は
# ID をすべて振り直し、Data API は ID も日時も指定できないので、どちらでも「ID ごと写した本番に、
# 写した後の差分だけを足す」移行ができない。そのための口。
#
# このプラグインのほかのエンドポイントと違い、**本体と同じ保存の経路を通さない**（->save を直接呼ぶ）。
# 再構築・公開キュー・リビジョン・cms_post_save などのコールバックを通さないのが目的（移行の途中で
# 公開や外部への同期が走らないようにする。再構築は書き終えてから別にする）。だから既定では動かず、
# 移行のスイッチ（mt-config.cgi の MtbProAllowObjectSync か、無ければプラグインの設定画面。既定 OFF）が ON で、
# システム管理者のときだけ動く。
#
# 比べてから書く。何度流しても同じ結果になる（同じなら書かない。書くのは違う項目だけ）:
#   - 書く側（source）と、ここ（target）の値を項目ごとに比べる。改行・制御文字・連続する空白の違いは同じとみなす
#     （XML のバックアップは制御文字を落とすので、落ちただけの違いで書き戻して壊さないため）
#   - since（写した時点）より後に target で変わったものは、既定では書かない（targetChanged / bothChanged）
#   - since より後に target で作られた、別物の同じ ID は書かない（idCollision。prefer / force でも書かない）
#   - target に無いものは、その ID で作る
#   - target にだけあるものは消さない（ここでは扱わない）

use strict;
use warnings;

use Digest::SHA;
use File::Basename qw(dirname);
use MT::Util ();
use MT::Util::Encode;
use MtbPro::Util qw(require_superuser require_file_upload deny_executable bool);

# 種類（バックアップの要素名）→ 読むときの土台のモデル
my %BASE = (
    entry       => 'entry',
    page        => 'entry',
    category    => 'category',
    folder      => 'category',
    asset       => 'asset',
    image       => 'asset',
    file        => 'asset',
    audio       => 'asset',
    video       => 'asset',
    template    => 'template',
    templatemap => 'templatemap',
    field       => 'field',
);

# 比べも書きもしない列。リビジョンの番号（target の履歴と合わない）、コメント・トラックバックの数
# （それらは持ち込まない）、テンプレートのファイルへのリンク（サーバーごとのパス）。
my %SKIP = map { $_ => 1 } qw(
    id class current_revision revision comment_count ping_count
    linked_file linked_file_mtime linked_file_size
);

# 本文のように「無い」と「空」を区別しない列。source に無ければ空として比べる（source で消した値を消すため）。
my %CLEARABLE = (
    entry    => [qw(text text_more excerpt keywords)],
    category => [qw(description)],
    asset    => [qw(description)],
    template => [qw(text)],
);

sub require_object_sync { MtbPro::Util::require_switch( $_[0], 'object_sync' ) }

# POST /objects/sync
sub sync_objects {
    my ( $app, $endpoint ) = @_;
    require_object_sync($app) or return;

    my $raw = $app->param('objects');
    return $app->error( 'A parameter "objects" is required.', 400 ) unless defined $raw && $raw ne '';
    my $objects = eval { MT::Util::from_json($raw) };
    return $app->error( 'A parameter "objects" must be a JSON array of objects.', 400 )
        unless ref $objects eq 'ARRAY';

    my $since = _ts( scalar $app->param('since') );
    return $app->error( 'A parameter "since" is required (YYYYMMDDhhmmss: when the target was copied from the source).', 400 )
        unless $since;
    my $prefer = scalar $app->param('prefer') || 'target';
    return $app->error( 'A parameter "prefer" must be target or source.', 400 ) unless $prefer =~ /\A(?:target|source)\z/;
    my %force = map { $_ => 1 } grep {length} split /[\s,]+/, ( scalar $app->param('force') || '' );
    my $commit = bool( scalar $app->param('commit') ) ? 1 : 0;

    my ( @items, %counts );
    for my $src (@$objects) {
        # 1件の失敗は、その件のエラーとして返して次へ進む（__DIE__ のハンドラに拾わせない）
        my $r = eval { local $SIG{__DIE__}; _sync_one( $app, $src, $since, $prefer, \%force, $commit ) };
        if ( my $err = $@ ) {
            $err =~ s/\s+\z//;
            $r = {
                type  => ( ref $src eq 'HASH' ? $src->{type} : undef ),
                id    => ( ref $src eq 'HASH' ? $src->{id} : undef ),
                state => 'error', action => 'none', error => "$err",
            };
        }
        $counts{ $r->{state} }++;
        push @items, $r;
    }
    +{  commit       => $commit ? \1 : \0,
        since        => $since,
        prefer       => $prefer,
        counts       => \%counts,
        totalResults => scalar @items,
        items        => \@items,
    };
}

sub _sync_one {
    my ( $app, $src, $since, $prefer, $force, $commit ) = @_;
    die "Each object needs a type and an id.\n" unless ref $src eq 'HASH' && $src->{type} && $src->{id};
    _check_input($src);
    my $type = $src->{type};
    my $id   = $src->{id};
    my $base = $BASE{$type} or die "This type cannot be synced: $type\n";
    my $model = MT->model($type) or die "No such model on this MT: $type\n";
    my $values = $src->{values} || {};

    my $out = { type => $type, id => $id + 0 };
    my $bmodel = MT->model($base);
    my $target = $bmodel->has_column('class') ? $bmodel->load( { id => $id, class => '*' } ) : $bmodel->load($id);

    # 書く列とメタ。この MT に無い項目（旧版にだけある列）は無視して返す
    my ( %cols, %meta, @ignored );
    for my $k ( sort keys %$values ) {
        next if $SKIP{$k};
        # メタ（カスタムフィールドなど）を先に見る。has_column はメタにも真を返す
        if    ( $model->has_meta && $model->is_meta_column($k) ) { $meta{$k} = $values->{$k} }
        elsif ( $model->has_column($k) )                           { $cols{$k} = $values->{$k} }
        else                                                       { push @ignored, $k }
    }
    for my $k ( @{ $CLEARABLE{$base} || [] } ) {
        $cols{$k} = '' if !exists $cols{$k} && $model->has_column($k);
    }
    $out->{ignored} = \@ignored if @ignored;
    _check_paths( $base, \%cols, \%meta );

    # ---- 無い: その ID で作る
    unless ($target) {
        $out->{state} = 'create';
        $out->{diff}  = [];
        if ($commit) {
            # 参照の検査は書くときだけ（下見では、同じ回で先に作るはずのカテゴリやアセットがまだ無い）
            _check_refs( $model, \%cols, $src );
            my $obj = $model->new;
            $obj->column( $_, $cols{$_} ) for keys %cols;
            $obj->meta( $_, $meta{$_} ) for keys %meta;
            $obj->id($id);
            $obj->set_tags( @{ $src->{tags} } ) if $src->{tags} && $obj->can('set_tags');
            $obj->save or die( ( $obj->errstr || 'save failed' ) . "\n" );
            _write_relations( $obj, $src );
            _remember( $base, $id, $obj );
        }
        $out->{action}  = 'create';
        $out->{applied} = $commit ? \1 : \0;
        _file_state( $out, $src, $commit ? MT->model('asset')->load( { id => $id, class => '*' } ) : undef, 1 );
        return $out;
    }

    # ---- ある: 比べる
    my @diff;
    my ( %wcols, %wmeta );
    if ( ( $target->can('class') && $target->has_column('class') ? $target->class : $type ) ne $type
        && !( $base eq 'asset' && $type eq 'asset' ) )
    {
        $out->{state}  = 'idCollision';
        $out->{action} = 'skip';
        $out->{reason} = sprintf( 'the target has a %s with this ID', $target->class );
        return $out;
    }
    for my $k ( sort keys %cols ) {
        next if _same( $target->column($k), $cols{$k} );
        push @diff, $k;
        $wcols{$k} = $cols{$k};
    }
    # メタは source に無いカスタムフィールドを空として比べる（source で消した値を消す）
    my %all_meta = %meta;
    if ( $target->has_meta ) {
        require MT::Meta;
        for my $m ( MT::Meta->metadata_by_class( ref $target ) ) {
            my $name = $m->{name};
            next unless $name =~ /\Afield\./;
            $all_meta{$name} = '' unless exists $all_meta{$name};
        }
    }
    for my $k ( sort keys %all_meta ) {
        next if _same( scalar $target->meta($k), $all_meta{$k} );
        push @diff, $k;
        $wmeta{$k} = $all_meta{$k};
    }
    my %rel = _relation_diff( $target, $src );
    push @diff, sort keys %rel;

    my $tc = $target->has_column('created_on')  ? ( $target->created_on  || '' ) : '';
    my $tm = $target->has_column('modified_on') ? ( $target->modified_on || '' ) : '';
    my $sc = $cols{created_on}  || '';
    my $sm = $cols{modified_on} || '';
    my $key = "$type:$id";

    # since より後に target で作られた別物（作成日が違う）。force でも書かない
    if ( $tc && $tc gt $since && $tc ne $sc ) {
        $out->{state}  = 'idCollision';
        $out->{action} = 'skip';
        $out->{diff}   = \@diff;
        $out->{reason} = "created on the target at $tc, after since";
        return $out;
    }

    my $state;
    if ( !@diff ) {
        $state = 'same';
    }
    elsif ( !$tm && !$sm ) {
        $state = 'unknown';    # 更新日時を持たない種類（アーカイブマッピング・フィールド定義）
    }
    else {
        # この口で前に書いたものは、そのとき書いた更新日時を覚えている。target の更新日時がそれのままなら、
        # target では変わっていない（source がまた変わっただけ。切り替えの日に差分を流し直すとき）
        my $wrote = _remembered( $base, $id );
        my $t_changed = $tm && $tm gt $since && $tm ne $sm && !( defined $wrote && $tm eq $wrote );
        my $s_changed = $sm && $sm gt $since;
        $state = !$t_changed ? 'update' : $s_changed ? 'bothChanged' : 'targetChanged';
    }
    $out->{state} = $state;
    $out->{diff}  = \@diff;

    my $write = $state eq 'update'
        || ( $state =~ /\A(?:targetChanged|bothChanged|unknown)\z/ && ( $prefer eq 'source' || $force->{$key} ) );
    $out->{action} = $state eq 'same' ? 'none' : $write ? 'update' : 'skip';

    if ( $write && $commit ) {
        _check_refs( $model, \%wcols, $src );
        $target->column( $_, $wcols{$_} ) for keys %wcols;
        $target->meta( $_, $wmeta{$_} ) for keys %wmeta;
        $target->set_tags( @{ $src->{tags} } ) if $rel{tags};
        if ( %wcols || %wmeta || $rel{tags} ) {
            $target->save or die( ( $target->errstr || 'save failed' ) . "\n" );
        }
        _write_relations( $target, $src, \%rel );
        _remember( $base, $id, $target );
    }
    $out->{applied} = ( $write && $commit ) ? \1 : \0;
    _file_state( $out, $src, $base eq 'asset' ? $target : undef, $write || $state eq 'same' );
    $out;
}

# 送られた1件の形を検査する。ID や値は load() の条件と column() にそのまま渡るので、ハッシュや配列が混ざると
# 条件として解釈される（Data::ObjectDriver は { op => ..., value => ... } の op を SQL に連結する）。
# ID は正の整数の文字列、values の値・タグは文字列（か null）だけを通す。関係（categories・assets）は
# [{id, primary|embedded}] の形だけ
sub _check_input {
    my ($src) = @_;
    my $is_id = sub { my ($v) = @_; defined $v && !ref $v && $v =~ /\A[1-9][0-9]*\z/ };
    my $plain = sub { my ($v) = @_; !ref $v };
    die "type must be a string.\n" if ref $src->{type};
    die "Unknown id: $src->{id}\n" unless $is_id->( $src->{id} );
    if ( exists $src->{values} && defined $src->{values} ) {
        die "values must be an object.\n" unless ref $src->{values} eq 'HASH';
        for my $k ( sort keys %{ $src->{values} } ) {
            die "values.$k must be a string, a number or null (not an object or an array).\n"
                unless $plain->( $src->{values}{$k} );
        }
    }
    if ( defined $src->{tags} ) {
        die "tags must be an array of strings.\n"
            unless ref $src->{tags} eq 'ARRAY' && !grep { !defined || ref } @{ $src->{tags} };
    }
    for my $rel ( [ categories => 'primary' ], [ assets => 'embedded' ] ) {
        my ( $name, $flag ) = @$rel;
        next unless defined $src->{$name};
        die "$name must be an array of objects.\n" unless ref $src->{$name} eq 'ARRAY';
        for my $p ( @{ $src->{$name} } ) {
            die "Each of $name must be an object with an id.\n" unless ref $p eq 'HASH';
            die "$name: invalid id: " . ( defined $p->{id} && !ref $p->{id} ? $p->{id} : '(not a number)' ) . "\n"
                unless $is_id->( $p->{id} );
            die "$name: $flag must be true or false.\n" unless $plain->( $p->{$flag} ) || _is_json_bool( $p->{$flag} );
        }
    }
    if ( defined $src->{file} ) {
        die "file must be an object.\n" unless ref $src->{file} eq 'HASH';
        die "file.sha256 must be a string.\n" if ref $src->{file}{sha256};
    }
    1;
}

sub _is_json_bool {
    my ($v) = @_;
    ref $v && ( ref $v eq 'JSON::PP::Boolean' || ref $v eq 'Types::Serialiser::Boolean' || ref $v eq 'JSON::XS::Boolean' );
}

# ファイルの置き場所になる値を検査する。アセットの file_path は restore_asset_file が書く先になり、テンプレートの
# outfile・アーカイブマッピングの file_template は再構築で書く先になる。ここを自由に書けると、サーバの任意の
# ファイル（mt-config.cgi やプラグインの .pm）を上書きできてしまう。正規のアセットはサイト（%r）かアーカイブ（%a）の
# 下にあり、出力先は相対パス。それ以外は断る
sub _check_paths {
    my ( $base, $cols ) = @_;
    my $dotdot = sub { my ($v) = @_; defined $v && $v =~ m{(?:\A|[/\\])\.\.(?:[/\\]|\z)} };
    my $bad    = sub { my ($v) = @_; $dotdot->($v) || ( defined $v && $v =~ /[\x00\\]/ ) };
    if ( $base eq 'asset' ) {
        for my $k (qw(file_path url)) {
            next unless defined $cols->{$k} && length $cols->{$k};
            die "$k must start with %r/ or %a/ (the site or archive path): $cols->{$k}\n"
                if $k eq 'file_path' && $cols->{$k} !~ m{\A%[ra]/};
            die "$k must not contain '..': $cols->{$k}\n" if $bad->( $cols->{$k} );
        }
        for my $k (qw(file_path file_name)) {
            next unless defined $cols->{$k} && length $cols->{$k};
            ( my $name = $cols->{$k} ) =~ s{.*/}{};
            die "This type of file is not allowed: $name\n" if MtbPro::Util::is_executable($name);
        }
    }
    my %out = ( template => 'outfile', templatemap => 'file_template' );
    if ( my $k = $out{$base} ) {
        my $v = $cols->{$k};
        # 出力先は MT のテンプレートタグを含められる（正規表現の \ など）ので、区切りとしての .. と先頭の / だけを見る。
        # 公開のときに MT が組み立てる値なので、ここで止められるのは文字どおりのものだけ（本体の公開機能の性質）
        die "$k must be relative to the site and must not contain '..': $v\n" if defined $v && ( $v =~ m{\A/} || $dotdot->($v) );
    }
    1;
}

# 親が無い・別サイトの親を指すものは書かない（ID がずれた参照を作らないため）
sub _check_refs {
    my ( $model, $cols, $src ) = @_;
    for my $k (qw(blog_id author_id)) {
        die "$k must be a numeric ID: $cols->{$k}\n" if defined $cols->{$k} && $cols->{$k} ne '' && $cols->{$k} !~ /\A\d+\z/;
    }
    if ( exists $cols->{blog_id} && $cols->{blog_id} ) {
        MT->model('blog')->load( $cols->{blog_id} ) or die "The site $cols->{blog_id} does not exist on the target.\n";
    }
    if ( $cols->{author_id} ) {
        MT->model('author')->load( $cols->{author_id} ) or die "The user $cols->{author_id} does not exist on the target.\n";
    }
    my $blog_id = $cols->{blog_id};
    for my $p ( @{ $src->{categories} || [] } ) {
        my $cat = MT->model('category')->load( { id => $p->{id}, class => '*' } )
            or die "The category $p->{id} does not exist on the target.\n";
        die "The category $p->{id} belongs to another site.\n" if $blog_id && $cat->blog_id != $blog_id;
    }
    for my $a ( @{ $src->{assets} || [] } ) {
        MT->model('asset')->load( { id => $a->{id}, class => '*' } )
            or die "The asset $a->{id} does not exist on the target.\n";
    }
    1;
}

# 記事の所属カテゴリ（placement）・関連アセット（objectasset）・タグ。source が持たない項目は触らない
sub _relation_diff {
    my ( $target, $src ) = @_;
    my %rel;
    if ( $src->{categories} && $target->isa('MT::Entry') ) {
        my $t = join ',', sort map { $_->category_id . ':' . ( $_->is_primary ? 1 : 0 ) }
            MT->model('placement')->load( { entry_id => $target->id } );
        my $s = join ',', sort map { $_->{id} . ':' . ( $_->{primary} ? 1 : 0 ) } @{ $src->{categories} };
        $rel{categories} = 1 if $t ne $s;
    }
    if ( $src->{assets} && $target->isa('MT::Entry') ) {
        my $t = join ',', sort map { $_->asset_id . ':' . ( $_->embedded ? 1 : 0 ) }
            MT->model('objectasset')->load( { object_ds => 'entry', object_id => $target->id } );
        my $s = join ',', sort map { $_->{id} . ':' . ( $_->{embedded} ? 1 : 0 ) } @{ $src->{assets} };
        $rel{assets} = 1 if $t ne $s;
    }
    if ( $src->{tags} && $target->can('get_tags') ) {
        my $t = join "\n", sort $target->get_tags;
        my $s = join "\n", sort @{ $src->{tags} };
        $rel{tags} = 1 if $t ne $s;
    }
    %rel;
}

sub _write_relations {
    my ( $obj, $src, $rel ) = @_;
    return unless $obj->isa('MT::Entry');
    if ( $src->{categories} && ( !$rel || $rel->{categories} ) ) {
        $_->remove for MT->model('placement')->load( { entry_id => $obj->id } );
        for my $p ( @{ $src->{categories} } ) {
            my $pl = MT->model('placement')->new;
            $pl->entry_id( $obj->id );
            $pl->blog_id( $obj->blog_id );
            $pl->category_id( $p->{id} );
            $pl->is_primary( $p->{primary} ? 1 : 0 );
            $pl->save or die $pl->errstr . "\n";
        }
        $obj->clear_cache('category') if $obj->can('clear_cache');
    }
    if ( $src->{assets} && ( !$rel || $rel->{assets} ) ) {
        $_->remove for MT->model('objectasset')->load( { object_ds => 'entry', object_id => $obj->id } );
        for my $a ( @{ $src->{assets} } ) {
            my $oa = MT->model('objectasset')->new;
            $oa->blog_id( $obj->blog_id );
            $oa->object_ds('entry');
            $oa->object_id( $obj->id );
            $oa->asset_id( $a->{id} );
            $oa->embedded( $a->{embedded} ? 1 : 0 );
            $oa->save or die $oa->errstr . "\n";
        }
    }
}

# アセットのファイル。source が sha256 を送ってきたら、target のファイルと比べて要るかを返す
# （送るのは POST /sites/:site_id/assets/:asset_id/restoreFile）
sub _file_state {
    my ( $out, $src, $asset, $may_write ) = @_;
    my $f = $src->{file};
    return unless ref $f eq 'HASH' && $f->{sha256};
    my $path = $asset ? $asset->file_path : undef;
    my $state
        = !$asset                        ? 'missing'
        : !defined $path || !-f $path    ? 'missing'
        : _sha256($path) eq lc $f->{sha256} ? 'same'
        :                                  'differs';
    $out->{file} = $state;
    # 無いファイルは置いてよい（本番から消えたファイルを戻すだけ）。違うファイルは書いてよいときだけ
    $out->{fileNeeded} = ( $state eq 'missing' || ( $state eq 'differs' && $may_write ) ) ? \1 : \0;
}

# $path が $root の下にあるか（.. を含むもの・root の外を指すシンボリックリンクの下は外とみなす）
sub _inside {
    my ( $path, $root ) = @_;
    return 0 if grep { m{(?:\A|/)\.\.(?:/|\z)} } $path, $root;
    my $r = _resolve($root) // return 0;
    my $d = _resolve( File::Basename::dirname($path) ) // return 0;
    $d eq $r || index( $d, "$r/" ) == 0;
}

# ディレクトリの実体のパス。まだ無いところは在る所までさかのぼって実体を見て、無い部分をつなげ直す
# （サイトのディレクトリがまだ無いとき、さかのぼった親だけを比べるとサイトの外と判定していた。0.6.0〜0.8.1）。
# 無い部分にシンボリックリンクは無く、.. は _inside が先に断っている
sub _resolve {
    my ($dir) = @_;
    require Cwd;
    $dir =~ s{/+\z}{} if length $dir > 1;
    my @rest;
    while ( !-d $dir ) {
        my $parent = File::Basename::dirname($dir);
        return undef if $parent eq $dir;
        unshift @rest, File::Basename::basename($dir);
        $dir = $parent;
    }
    my $real = Cwd::realpath($dir) // return undef;
    $real =~ s{/\z}{};
    join '/', $real, @rest;
}

sub _sha256 {
    my ($path) = @_;
    my $sha = Digest::SHA->new(256);
    $sha->addfile( $path, 'b' );
    $sha->hexdigest;
}

# 比べるときにそろえる: 改行、XML に入らない制御文字（消す）、連続する空白・タブ、前後の空白。
# 空と 0 は同じとみなす（チェックボックスのカスタムフィールド・未設定の数値）
sub _norm {
    my ($v) = @_;
    $v = '' unless defined $v;
    $v = "$v";
    $v = MT::Util::Encode::decode_utf8_unless_flagged($v);
    $v =~ s/\r\n?/\n/g;
    $v =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f]//g;    # XML のバックアップは落とす（空白にはしない）
    $v =~ s/[ \t]+/ /g;
    $v =~ s/\A\s+|\s+\z//g;
    $v = '' if $v eq '0';
    $v;
}

sub _same { _norm( $_[0] ) eq _norm( $_[1] ) }

# 書いたときの更新日時を覚える（mt_plugindata。キーは objsync:<種類>:<ID>）。表を足さずに済ませるため
sub _mark_key { "objsync:$_[0]:$_[1]" }

sub _remembered {
    my ( $base, $id ) = @_;
    my $pd = MT->model('plugindata')->load( { plugin => 'MtbPro', key => _mark_key( $base, $id ) } ) or return undef;
    my $data = $pd->data;
    ref $data eq 'HASH' ? $data->{modified_on} : undef;
}

sub _remember {
    my ( $base, $id, $obj ) = @_;
    return unless $obj->has_column('modified_on');
    my $class = MT->model('plugindata');
    my $pd = $class->load( { plugin => 'MtbPro', key => _mark_key( $base, $id ) } ) || $class->new;
    $pd->plugin('MtbPro');
    $pd->key( _mark_key( $base, $id ) );
    $pd->data( { modified_on => scalar $obj->modified_on } );
    $pd->save or die $pd->errstr . "\n";
}

sub _ts {
    my ($v) = @_;
    return undef unless defined $v;
    ( my $d = $v ) =~ s/\D//g;
    return undef unless length $d >= 8;
    substr( $d . '000000', 0, 14 );
}

# POST /sites/:site_id/assets/:asset_id/restoreFile
# アセットのファイルだけを、記録（ID・URL・日時）に触れずに所定の場所へ置く。
# replace と違って、ファイルが無くても置ける（移行で記録だけ作ったアセット）。記録は保存しない
sub restore_asset_file {
    my ( $app, $endpoint ) = @_;
    require_object_sync($app) or return;
    require_file_upload($app) or return;
    my $site = $app->blog;
    return $app->error( 'Site not found', 404 ) unless $site && $site->id;

    my $asset = MT->model('asset')->load( { id => scalar $app->param('asset_id'), blog_id => $site->id, class => '*' } )
        or return $app->error( 'Asset not found', 404 );
    my $path = $asset->file_path;
    return $app->error( 'This asset has no file path (it may be a link).', 400 ) unless defined $path && length $path;
    # 書く先はサイトかアーカイブのディレクトリの中だけ。実際のファイル名でも実行形式を断る（file_name だけを見ると、
    # file_path を mt-config.cgi などにしたアセットで任意のファイルを上書きできてしまう）
    deny_executable( $app, $asset->file_name || $path ) or return;
    ( my $base_name = $path ) =~ s{.*[/\\]}{};
    deny_executable( $app, $base_name ) or return;
    my $inside = 0;
    for my $root ( grep { defined && length } $site->site_path, ( $site->can('archive_path') ? $site->archive_path : () ) ) {
        $inside = 1 if _inside( $path, $root );
    }
    return $app->error( "The file path of this asset is outside the site: $path", 400 ) unless $inside;

    my ( $fh, $info ) = $app->upload_info('file');
    return $app->error( 'A parameter "file" is required.', 400 ) unless $fh;
    my $tmp = do { local $/; binmode $fh; <$fh> };
    my $sum = Digest::SHA::sha256_hex($tmp);
    my $want = scalar $app->param('sha256');
    return $app->error( "The file does not match sha256 (got $sum).", 400 ) if $want && lc $want ne $sum;

    my $existed = -f $path ? 1 : 0;
    if ( $existed && _sha256($path) eq $sum ) {
        return +{ path => $path, bytes => length($tmp), sha256 => $sum, written => \0, overwritten => \0 };
    }
    my $fmgr = $site->file_mgr || do { require MT::FileMgr; MT::FileMgr->new('Local') };
    my $dir = dirname($path);
    $fmgr->mkpath($dir) or return $app->error( 'Cannot create directory: ' . $fmgr->errstr, 500 )
        unless $fmgr->exists($dir);
    defined( $fmgr->put_data( $tmp, $path, 'upload' ) )
        or return $app->error( 'Cannot write the file: ' . $fmgr->errstr, 500 );
    $asset->remove_cached_files if $existed;
    +{ path => $path, bytes => length($tmp), sha256 => $sum, written => \1, overwritten => $existed ? \1 : \0 };
}

1;
