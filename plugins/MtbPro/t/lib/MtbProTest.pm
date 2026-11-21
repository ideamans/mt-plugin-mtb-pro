package MtbProTest;

# MtbPro のテストの共通部品。
#
# テストは MT 本体のテスト基盤（MT::Test::Env / MT::Test::DataAPI）の上で動く。
# 初期データ（db_data）の細部に頼らないよう、権限つきのユーザーは各テストで作る。

use strict;
use warnings;

use base 'Exporter';
our @EXPORT_OK = qw(user_with body_of last_log_message open_endpoints);

use Test::More ();
use MT::Test::Permission;

# テスト名を日本語で書くので、TAP の出力を UTF-8 にする（しないと化ける）。
{
    my $builder = Test::More->builder;
    binmode $_, ':encoding(UTF-8)' for $builder->output, $builder->failure_output, $builder->todo_output;
}

my $seq = 0;

# user_with($name, $blog_id, @permissions) は、そのサイトで @permissions を持つ
# ユーザーを作る（専用のロールを作って割り当てる）。権限が空なら割り当てない。
sub user_with {
    my ( $name, $blog_id, @perms ) = @_;
    my $author = MT::Test::Permission->make_author( name => $name, nickname => "$name nick" );
    if (@perms) {
        my $role = MT::Test::Permission->make_role(
            name        => 'mtbpro test role ' . ++$seq,
            permissions => join( ',', map {"'$_'"} @perms ),
        );
        require MT::Association;
        MT::Association->link( $author, $role, MT->model('blog')->load($blog_id) );
    }
    $author;
}

# body_of($body) は Data API の応答を Perl のデータにする。
sub body_of {
    my ($body) = @_;
    require MT::Util;
    MT::Util::from_json($body);
}

# last_log_message() はシステムログの最新の1件の本文。
# MT::Log は種類（class）ごとに分かれていて、条件なしの load は system しか返さない。
# 記事の変更のログ（class entry）なども見るため、全種類から引く。
sub last_log_message {
    my $log = MT->model('log')->load( { class => '*' }, { sort => 'id', direction => 'descend', limit => 1 } );
    $log ? $log->message : '';
}

# open_endpoints() は、管理画面で「すべて許可する（構築時）」「全員に許可する」を選んで保存したのと同じ状態にする。
# 既定は安全側（どのエンドポイントも閉じている）なので、個々の機能のテストは最初にこれを呼ぶ
sub open_endpoints {
    MT->component('MtbPro')->save_config( { restricted => 0, all_users => 1 }, 'system' );
}

1;
