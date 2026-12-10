#include <stdio.h>
#include "rules.h"
int main(void) {
    yum_Hex a = {0, 0}, b = {2, -1};
    yum_Tile t = { b, yum_Terrain_hill, 2 };
    t = yum_raise(t, 3);
    printf("cost %lld, distance %lld, height %d\n", (long long)yum_move_cost(t.terrain, t.height), (long long)yum_hex_distance(a, b), t.height);
    printf("%s is_long=%d asked=%lld\n", yum_terrain_name(yum_Terrain_forest), yum_is_long("mountain"), (long long)yum_asked());
    printf("saved=%d bad=%d\n", yum_save_note("note.txt"), yum_save_note("/no/such/dir/note.txt"));
    return 0;
}
