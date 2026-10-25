package MtbPro::DataAPI::BlockEditor;

# ブロックエディタ（MTBlockEditor）のカスタムブロック。
#
# 標準の Data API にはカスタムブロックのエンドポイントが1本も無い。サイト 0 は
# 全体共通（グローバル）のブロック。本文の形は MT 自身のブロックの書き出し
# （Block::export_to_json）と同じにしてあるので、管理画面で書き出した JSON を
# そのまま block= に渡せる。

use strict;
use warnings;

use MT::Log;
use MtbPro::Util qw(json_param);

my @COLUMNS = qw(identifier class_name label icon html can_remove_block wrap_root_block
    preview_header block_display_options show_preview);

sub _model {
    my ($app) = @_;
    my $model = MT->model('be_block');
    return $app->error( 'The MTBlockEditor plugin is not enabled.', 404 ) unless $model;
    $model;
}

# new_from_json の第2引数は省けない。省くと MTBlockEditor の component() が
# 使われるが、これは正規表現のマッチをスカラーで評価して 1 を返すので、
# 「1 に translate が無い」で 500 になる（9.0.9 の MTBlockEditor 1.3.3 で確認。
# 本体の呼び出し元はいつもテーマを渡すので表に出ていない）。
sub _from_json {
    my ( $model, $data ) = @_;
    $model->new_from_json( {%$data}, MT->component('MTBlockEditor') );
}

# MTBlockEditor の検証は、ラベルが空でも identifier にハイフンがあっても
# アイコンが大きすぎても、同じ「Invalid value」しか返さない（実地テストで
# identifier=tmp-banner が 409 Invalid value になり、何を直せばよいか分からなかった）。
# 同じ条件を先に見て、どの項目がなぜ駄目かを返す。重なりの判定は本体に任せる。
# 見るのは new_from_json に渡す前の値。ラベルが無いと new_from_json の中の
# 翻訳で落ちて 500 になる。
my $MAX_ICON = 10 * 1024 * 1.4;    # MTBlockEditor の MAX_ICON_SIZE_HARD と同じ

sub _validate {
    my ( $app, $data ) = @_;
    my $label = $data->{label};
    return $app->error( 'A "label" is required.', 400 )
        unless defined $label && $label ne '';
    my $identifier = $data->{identifier};
    return $app->error( 'An "identifier" is required.', 400 )
        unless defined $identifier && $identifier ne '';
    return $app->error(
        qq{Invalid "identifier": $identifier. Use only letters, digits and underscores (no hyphens), e.g. } . _suggest($identifier),
        400 )
        unless $identifier =~ /\A[a-zA-Z0-9_]+\z/;
    return $app->error( sprintf( 'The "icon" is too large (%d bytes; at most about 10KB before base64).', length $data->{icon} ), 400 )
        if length( $data->{icon} // '' ) > $MAX_ICON;
    1;
}

sub _suggest {
    my ($v) = @_;
    ( my $s = $v ) =~ s/[^a-zA-Z0-9_]+/_/g;
    $s =~ s/\A_+|_+\z//g;
    length $s ? $s : 'my_block';
}

# 先に _validate を通していれば、本体の save が断る理由は identifier の重なりだけ（409）。
sub _save {
    my ( $app, $block ) = @_;
    $block->save or return $app->error( 'Saving block failed: ' . $block->errstr, 409 );
    1;
}

sub _site_id {
    my ($app) = @_;
    my $id = $app->param('site_id');
    defined $id && $id =~ /\A\d+\z/ ? $id : 0;
}

sub _can_edit {
    my ( $app, $blog_id ) = @_;
    my $user = $app->user;
    return 1 if $user->is_superuser;
    my $perms = $user->permissions($blog_id);
    return 1 if $perms && $perms->can_do('edit_be_blocks');
    $app->error( 'Do not have permission to edit custom blocks.', 403 );
}

sub _resource {
    my ($block) = @_;
    +{ id => $block->id, siteId => $block->blog_id, %{ $block->export_to_json } };
}

sub _load {
    my ($app) = @_;
    my $model = _model($app) or return;
    my $block = $model->load( { id => scalar $app->param('block_id'), blog_id => _site_id($app) } );
    return $app->error( 'Block not found', 404 ) unless $block;
    $block;
}

sub list {
    my ( $app, $endpoint ) = @_;
    my $model = _model($app) or return;
    my $blog_id = _site_id($app);
    _can_edit( $app, $blog_id ) or return;
    my @blocks = $model->load( { blog_id => $blog_id }, { sort => 'identifier' } );
    +{ totalResults => scalar @blocks, items => [ map { _resource($_) } @blocks ] };
}

sub get {
    my ( $app, $endpoint ) = @_;
    my $block = _load($app) or return;
    _can_edit( $app, $block->blog_id ) or return;
    _resource($block);
}

sub create {
    my ( $app, $endpoint ) = @_;
    my $model = _model($app) or return;
    my $blog_id = _site_id($app);
    _can_edit( $app, $blog_id ) or return;
    my $data = json_param( $app, 'block' ) or return;
    _reject_unknown( $app, $data ) or return;

    # 管理画面で新しく作るときの既定は「div で包む」。export の形では
    # wrap_root_block を省くと包まない扱いになるので、作成時だけ補う。
    $data->{wrap_root_block} = 1 unless exists $data->{wrap_root_block};
    # icon を省くと MTBlockEditor の検証（length $self->icon）が未定義の値で警告を出す。
    $data->{icon} = '' unless defined $data->{icon};
    _validate( $app, $data ) or return;
    my $block = _from_json( $model, $data );
    $block->blog_id($blog_id);
    _save( $app, $block ) or return;
    _log( $app, $block, 'created' );
    _resource($block);
}

# 書いた項目だけを変える。identifier も変えられる（他と重なれば 409）。
sub update {
    my ( $app, $endpoint ) = @_;
    my $block = _load($app) or return;
    _can_edit( $app, $block->blog_id ) or return;
    my $data = json_param( $app, 'block' ) or return;
    _reject_unknown( $app, $data ) or return;

    my %merged = ( %{ $block->export_to_json }, %$data );
    _validate( $app, \%merged ) or return;
    my $fresh = _from_json( _model($app), \%merged );
    for my $col (qw(identifier class_name label icon html can_remove_block root_block
        preview_header addable_block_types show_preview))
    {
        $block->$col( $fresh->$col );
    }
    _save( $app, $block ) or return;
    _log( $app, $block, 'updated' );
    _resource($block);
}

sub delete {
    my ( $app, $endpoint ) = @_;
    my $block = _load($app) or return;
    _can_edit( $app, $block->blog_id ) or return;
    my $res = _resource($block);
    $block->remove or return $app->error( 'Removing block failed: ' . $block->errstr, 500 );
    _log( $app, $block, 'deleted' );
    $res;
}

# 綴り違いを黙って捨てると、書いたはずの項目が反映されない。
sub _reject_unknown {
    my ( $app, $data ) = @_;
    my %known = map { $_ => 1 } @COLUMNS, qw(id siteId);
    my @unknown = sort grep { !$known{$_} } keys %$data;
    return 1 unless @unknown;
    $app->error( 'Unknown block fields: ' . join( ', ', @unknown ) . ' (use: ' . join( ', ', @COLUMNS ) . ')', 400 );
}

sub _log {
    my ( $app, $block, $what ) = @_;
    $app->log(
        {   message  => sprintf( "Custom block '%s' (ID: %s) %s by '%s'", $block->identifier, $block->id, $what, $app->user->name ),
            level    => MT::Log::INFO(),
            class    => 'be_block',
            category => 'edit',
            blog_id  => $block->blog_id,
        }
    );
}

1;
