cmake_minimum_required(VERSION 3.20)
project(examplecpp LANGUAGES CXX)

include(.wraith/cmake/wraith.cmake)

wraith_add_plugin(examplecpp src/plugin.cpp)
