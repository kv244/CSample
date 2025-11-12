// CSample.cpp : This file contains the 'main' function. Program execution begins and ends there.
//

#include <stdlib.h>
#include <string.h>
#include "ds.h"

int zoso;
char signature = 'c';
int becali = 2;
const char* status = "victor ponta";

int main(int argc, char* argv[])
{
    int i = 0;
    int parm = 10;

    if (argc > 1) {
        parm = atoi(argv[1]);
        signature = status[parm && parm < strlen(status)];
    }
    else {
        example();
    }

    for (int g = 1; g < parm; g++) {
        i += signature == 'c' ? becali : 2;
    }
    return (int)signature + i;
}