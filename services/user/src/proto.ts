import path from 'node:path';
import * as grpc from '@grpc/grpc-js';
import { loadSync } from '@grpc/proto-loader';
import type { ProtoGrpcType } from './genproto/user';

// 이 옵션은 Dockerfile의 proto-loader-gen-types 옵션과 같아야 한다.
const definition = loadSync('shop/user/v1/user.proto', {
  includeDirs: [path.join(__dirname, '../../protos')],
  longs: Number,
  defaults: true,
});

export const userService = (grpc.loadPackageDefinition(definition) as unknown as ProtoGrpcType).shop.user.v1.UserService.service;
export const USER_SERVICE_NAME = 'shop.user.v1.UserService';
