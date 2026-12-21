cmake_minimum_required(VERSION 3.20)
project(examplec LANGUAGES C)

include(.wraith/cmake/wraith.cmake)

wraith_add_plugin(examplec src/plugin.c)
